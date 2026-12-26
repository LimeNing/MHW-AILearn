-- ai/micro_pool.lua
-- =============================================================================
-- 单招安全池（按距离分池）
--
--   entries[A][distance][B] = {
--       samples, hits, player_loss, monster_loss, bursts, max_hit,
--       dir_weights, -- 只记录方向，不参与选招
--       id,          -- 连招段唯一 ID（mon_id:A-B），学习时固定并持久化
--   }
--
-- 选招：当前距离池软优先
--   0_1000 -> 0_1000 优先，1000_1800 也可选
--   1000_1800 -> 1000_1800
--   1800_2800 -> 1800_2800
--   2800_4000 -> 2800_4000
--   > 4000 -> 4000_plus（记录/选招归入最远池 2800_4000）
--
-- 选招时把允许的距离池合并后，再按伤害/爆发/范围评分。
-- =============================================================================

local LogText = require("ai.log_text")
local SkillUtil = require("ai.skill_util")

local Pool = {}
Pool.__index = Pool
Pool.SCHEMA = 3

local DIST_NEAR = "0_1000"
local DIST_MID = "1000_1800"
local DIST_FAR = "1800_2800"
local DIST_VERY_FAR = "2800_4000"
local DIST_PLUS = "4000_plus"

local ensureDir
ensureDir = function(path)
    if _G.MHW_AILearn_DiskEnabled ~= true then return false end
    if type(path) ~= "string" or path == "" or path == "." then return false end
    if lfs and lfs.attributes and lfs.attributes(path) then return true end
    if not (lfs and lfs.mkdir) then return false end
    local ok = pcall(lfs.mkdir, path)
    if ok and lfs.attributes(path) then return true end
    local parent = path:match("^(.*)/[^/]+$")
    if parent then ensureDir(parent) end
    ok = pcall(lfs.mkdir, path)
    return ok and lfs.attributes(path) ~= nil
end

-- 旧距离分段池迁移：把 entries[A][旧段] 合并到新段键（无对应数据时直接改名）
local LEGACY_DISTANCE_KEYS = {
    { old = "1800_2600", new = "1800_2800" },
    { old = "2600_3600", new = "2800_4000" },
    { old = "3600_plus", new = "4000_plus" },
}

local function mergeLegacyPool(dst, src)
    for b, entry in pairs(src) do
        local cur = dst[b]
        if type(cur) ~= "table" then
            dst[b] = entry
        elseif type(entry) == "table" then
            cur.samples = (cur.samples or 0) + (tonumber(entry.samples) or 0)
            cur.hits = (cur.hits or 0) + (tonumber(entry.hits) or 0)
            cur.player_loss = (cur.player_loss or 0) + (tonumber(entry.player_loss) or 0)
            cur.monster_loss = (cur.monster_loss or 0) + (tonumber(entry.monster_loss) or 0)
            cur.bursts = (cur.bursts or 0) + (tonumber(entry.bursts) or 0)
            cur.max_hit = math.max(tonumber(cur.max_hit) or 0, tonumber(entry.max_hit) or 0)
            cur.observe_samples = (cur.observe_samples or 0) + (tonumber(entry.observe_samples) or 0)
            cur.observe_hits = (cur.observe_hits or 0) + (tonumber(entry.observe_hits) or 0)
            cur.observe_p = (cur.observe_p or 0) + (tonumber(entry.observe_p) or 0)
            cur.burn_weight = (cur.burn_weight or 0) + (tonumber(entry.burn_weight) or 0)
            if type(entry.dir_weights) == "table" then
                cur.dir_weights = cur.dir_weights or {}
                for dk, dv in pairs(entry.dir_weights) do
                    cur.dir_weights[dk] = (cur.dir_weights[dk] or 0) + (tonumber(dv) or 0)
                end
            end
        end
    end
end

local function migrateLegacyDistances(data)
    local changed = false
    for _, row in pairs(data.entries or {}) do
        if type(row) == "table" then
            for _, map in ipairs(LEGACY_DISTANCE_KEYS) do
                local oldPool = row[map.old]
                if type(oldPool) == "table" then
                    if type(row[map.new]) ~= "table" then
                        row[map.new] = oldPool
                    else
                        mergeLegacyPool(row[map.new], oldPool)
                    end
                    row[map.old] = nil
                    changed = true
                end
            end
        end
    end
    return changed
end

-- 旧数据迁移：为缺少 id 的条目补上连招段 ID（mon_id:A-B）并标记待保存；
-- 已有 id 保持不变，保证“学习时固定下来”。
local function migrateEntryIds(data, mon_id)
    local changed = false
    for aKey, row in pairs(data.entries or {}) do
        if type(row) == "table" then
            local aFsm = tonumber(aKey) or aKey
            for _, pool in pairs(row) do
                if type(pool) == "table" then
                    for bFsm, entry in pairs(pool) do
                        if type(bFsm) == "number" and type(entry) == "table"
                            and (type(entry.id) ~= "string" or entry.id == "") then
                            entry.id = SkillUtil.comboId(mon_id, aFsm, bFsm)
                            changed = true
                        end
                    end
                end
            end
        end
    end
    return changed
end

function Pool.new(core, config, log, subdir)
    local self = setmetatable({}, Pool)
    self.core = core
    self.config = config
    self.log = log
    self.subdir = subdir or "micro"
    self.dir = (config.data_dir or "MHW-AILearn/data") .. "/" .. self.subdir
    self.cache = {}
    self._pick_cache = {}
    -- 选招多样性用内存态：最近被选的 B 时间、最近选招序列（不写盘）
    self.recent = {}
    self.history = {}
    ensureDir(self.dir)
    return self
end

function Pool:setConfig(config)
    self.config = config
    local dir = (config.data_dir or "MHW-AILearn/data") .. "/" .. (self.subdir or "micro")
    if dir ~= self.dir then
        self.dir = dir
        self.cache = {}
        ensureDir(self.dir)
    end
    -- F9 改参数（如 micro_fallback_min_damage）后候选缓存全部失效
    self._pick_cache = {}
    -- 伤害一致性窗口只在内存中保留，参数重载后重新统计
    self._damage_windows = {}
    -- DoT 首次招式待归属记录（仅内存）
    self._pending_burn = {}
end

function Pool:path(mon_id)
    return self.dir .. "/" .. tostring(mon_id) .. ".lua"
end

function Pool:load(mon_id)
    local cached = self.cache[mon_id]
    if cached then return cached end

    local data = self.core.loadLuaFile(self:path(mon_id))
    local incompatible = type(data) == "table" and data.schema ~= Pool.SCHEMA
    if type(data) ~= "table" or data.schema ~= Pool.SCHEMA then
        data = {
            schema = Pool.SCHEMA,
            mon_id = mon_id,
            entries = {},
        }
        if incompatible then data.dirty = true end
    end
    data.entries = data.entries or {}
    -- 旧距离池键迁移到新分段（1800_2600→1800_2800、2600_3600→2800_4000、3600_plus→4000_plus）
    if migrateLegacyDistances(data) then data.dirty = true end
    if migrateEntryIds(data, mon_id) then data.dirty = true end
    data.a_damage = type(data.a_damage) == "table" and data.a_damage or {}
    data.a_idle = type(data.a_idle) == "table" and data.a_idle or {}
    -- 攻击/待机权重上限裁剪（历史存档超限值也收回到上限）
    local dmgCap = tonumber(self.config.micro_a_damage_cap) or 52
    local idleCap = tonumber(self.config.micro_a_idle_cap) or 51
    if dmgCap > 0 then
        for key, value in pairs(data.a_damage) do
            local n = tonumber(value) or 0
            if n > dmgCap then
                data.a_damage[key] = dmgCap
                data.dirty = true
            end
        end
    end
    if idleCap > 0 then
        for key, value in pairs(data.a_idle) do
            local n = tonumber(value) or 0
            if n > idleCap then
                data.a_idle[key] = idleCap
                data.dirty = true
            end
        end
    end
    -- [隔离：空伤害池] 不再初始化/合并 no_damage；旧文件中的该字段原样保留
    -- if type(data.no_damage) ~= "table" then data.no_damage = {} end
    self.cache[mon_id] = data
    -- self:mergeNoDamage(mon_id)
    return data
end

function Pool:save(mon_id, reason)
    local data = self.cache[mon_id]
    if not data or not data.dirty then return true end
    if not (self.core and self.core.diskEnabled) then
        data.dirty = nil
        return true
    end

    data.updated_at = os.time()
    data.dirty = nil
    local header = string.format("-- MHW Micro SafePool | %s | %s", tostring(mon_id), tostring(reason or "auto"))
    local content = header .. "\nreturn " .. self.core.encode(data) .. "\n"
    local ok, err = self.core.writeFileAtomic(self:path(mon_id), content)
    data.dirty = not ok

    if not ok then
        self.log:error("micro_save", "保存 %s 失败: %s", tostring(mon_id), tostring(err))
        return false
    end
    self.log:debug("micro_save", "已保存单招安全池 %s", tostring(mon_id))
    return true
end

function Pool:saveAll(reason)
    for mon_id in pairs(self.cache) do
        self:save(mon_id, reason)
    end
end

-- 样本时间衰减：entry.updated 记录上次写入样本的时刻，选招/写入时按半衰期折算。
-- 旧存档没有 updated 字段时视为未衰减（第一次写入样本后开始计时）。
local DECAY_FIELDS = {
    "samples", "hits", "player_loss", "monster_loss", "bursts",
    "max_hit", "heavy_hits", "observe_samples", "observe_hits", "observe_p", "kind_weight", "burn_weight",
}

local function decayFactor(entry, now, halfLife)
    if not halfLife or halfLife <= 0 then return 1 end
    local last = tonumber(entry and entry.updated) or 0
    if last <= 0 or not now or now <= last then return 1 end
    return 0.5 ^ ((now - last) / halfLife)
end

local function decayEntry(entry, factor)
    if factor >= 1 then return end
    for _, k in ipairs(DECAY_FIELDS) do
        local v = tonumber(entry[k])
        if v then entry[k] = v * factor end
    end
    if type(entry.dir_weights) == "table" then
        for dk, dv in pairs(entry.dir_weights) do
            entry.dir_weights[dk] = (tonumber(dv) or 0) * factor
        end
    end
end

-- 阶段可覆盖全局先验样本数（profile.prior_samples）
local function priorOf(cfg, profile)
    local p = profile and tonumber(profile.prior_samples)
    if p and p > 0 then return p end
    return tonumber(cfg.micro_prior_samples) or 4
end

local function scoreOf(cfg, entry, profile, priority, context, now, df)
    if not df then
        local halfLife = cfg.micro_sample_half_life or 0
        df = now and decayFactor(entry, now, halfLife) or 1
    end
    local samples = (tonumber(entry.samples) or 0) * df
    local p = (tonumber(entry.player_loss) or 0) * df
    local m = (tonumber(entry.monster_loss) or 0) * df
    local hits = (tonumber(entry.hits) or 0) * df
    local bursts = (tonumber(entry.bursts) or 0) * df
    local prior = priorOf(cfg, profile)
    local selfWeight = (cfg.micro_self_weight or 0.25)
        * ((profile and profile.self_weight) or 1)
    local burstWeight = (cfg.micro_burst_weight or cfg.micro_burst_bonus or 0.6)
        * ((profile and profile.burst_bonus) or 1)
    local damageWeight = (cfg.micro_damage_weight or 1.0)
        * ((profile and profile.damage_weight) or 1)
    local aoeWeight = (cfg.micro_aoe_weight or 1.8)
        * ((profile and profile.aoe_weight) or 1)
    local hitWeight = (profile and profile.hit_weight) or 0
    local deflectWeight = (profile and profile.deflect_weight) or 0

    local burstRate = samples > 0 and (bursts / samples) or 0
    local hitRate = hits / (samples + prior)
    -- 无伤窗口率（samples - hits 的净占比）作为“命中但无伤害/被见切无敌帧”的代理
    local noHitRate = 0
    if samples > 0 then
        noHitRate = math.max(0, samples - hits) / (samples + prior)
    end
    local aoe = (tonumber(entry.max_hit) or 0) * df
    if aoe < 0 then aoe = 0 elseif aoe > 1 then aoe = 1 end

    local damage = p / (samples + prior)
    local taken = m / (samples + prior)
    -- 方向只用于观察记录，不参与选招评分（怪物方向由游戏底层驱动）
    -- 玩家当前受击/硬直状态：玩家无法躲避时，优先命中率高的 B（方向由 orientation 决定）
    local reactBonus = 0
    if context and context.player_react then
        reactBonus = (cfg.micro_react_hit_bonus or 0) * hitRate
    end
    -- benefit：玩家损失相关（平均伤害、爆发率、单次大伤害、命中率、距离优先），
    -- 其方向由阶段 profile.orientation 决定（善意=-1 时越低越好）；
    -- cost：怪物自损，独立于方向始终惩罚，善意/恶意都会回避怪物自己掉血。
    local benefit = damageWeight * damage
        + burstWeight * burstRate
        + aoeWeight * aoe
        + hitWeight * hitRate
        + (cfg.micro_distance_priority_bonus or 0) * (priority or 0)
        - deflectWeight * noHitRate
        + reactBonus
    local cost = selfWeight * taken
    return benefit, cost
end

-- 动态强度 + 阶段 profile + 最高概率上限
local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- pickWeighted 复用缓冲表，避免每次选招都新建 values/weights 表
local scratchValues, scratchWeights = {}, {}

local function pickWeighted(cfg, list, profile, context, opts)
    local n = #list
    if n == 0 then return nil end
    if n == 1 then return list[1] end
    opts = opts or {}

    local prior = priorOf(cfg, profile)
    local halfLife = cfg.micro_sample_half_life or 0
    local now = opts.now or os.time()
    local baseStrength = cfg.micro_strength or 2
    local minScale = cfg.micro_strength_min_scale or 0.55
    local orientation = (cfg.micro_orientation or 1)
        * ((profile and (profile.orientation or profile.direction)) or 1)
    local profileStrength = (profile and profile.strength) or 1
    local recent = opts.recent
    local cooldown = cfg.micro_diversity_cooldown or 0
    local diversityPenalty = cfg.micro_diversity_penalty or 0

    local values, weights = scratchValues, scratchWeights
    local sum = 0
    for i, item in ipairs(list) do
        local df = decayFactor(item.entry, now, halfLife)
        local samples = (tonumber(item.entry.samples) or 0) * df
        local confidence = samples / (samples + prior)
        local strength = baseStrength
            * (minScale + (1 - minScale) * confidence)
            * profileStrength
        local benefit, cost = scoreOf(cfg, item.entry, profile, item.priority, context, now, df)
        -- 最近被选过的 B 临时降权：避免同一招连续刷屏，与复读逻辑互补
        local penalty = 0
        if recent and cooldown > 0 and diversityPenalty > 0 then
            local last = recent[item.fsm]
            if last then
                local elapsed = now - last
                if elapsed >= 0 and elapsed < cooldown then
                    penalty = diversityPenalty * (1 - elapsed / cooldown)
                end
            end
        end
        -- 善良评分（仅善意阶段）：将“无伤”拆成多组条件综合判断
        --   kind：命中但无直接伤害（受击动作变化+无直伤）历史权重
        --   zeroRate：零掉血窗口率（总体）
        --   missRate：完全未命中/无接触率（无伤窗口中扣掉命中无伤）
        --   lowDamageRate：平均伤害越低越善良
        --   lowBurstRate：爆发窗口占比越低越善良
        --   lowMaxHitRate：单次最大伤害越低越善良
        --   再按玩家状态组合放大：低血 × 回血中 × 受击硬直
        local kindBonus = 0
        if orientation < 0 then
            local denom = samples + prior
            local hits = (tonumber(item.entry.hits) or 0) * df
            local kind = (tonumber(item.entry.kind_weight) or 0) * df
            local bursts = (tonumber(item.entry.bursts) or 0) * df
            local maxHit = (tonumber(item.entry.max_hit) or 0) * df
            local damage = (tonumber(item.entry.player_loss) or 0) * df / denom
            local zeroRate = math.max(0, samples - hits) / denom
            local missRate = math.max(0, samples - hits - kind) / denom
            local ref = tonumber(cfg.micro_kind_damage_ref) or 0.15
            local lowDamageRate = ref > 0 and (1 - math.min(1, damage / ref)) or 0
            local burstRate = samples > 0 and (bursts / samples) or 0
            local lowBurstRate = 1 - math.min(1, burstRate)
            local maxRef = tonumber(cfg.micro_kind_maxhit_ref) or 0.30
            local lowMaxHitRate = maxRef > 0 and (1 - math.min(1, maxHit / maxRef)) or 0
            local zeroW = (profile and tonumber(profile.zero_hp_bonus))
                or cfg.micro_kind_zero_hp_weight or 0
            local missW = (profile and tonumber(profile.miss_bonus))
                or cfg.micro_kind_miss_weight or 0
            local lowW = (profile and tonumber(profile.low_damage_bonus))
                or cfg.micro_kind_low_damage_weight or 0
            local lowBurstW = (profile and tonumber(profile.low_burst_bonus))
                or cfg.micro_kind_low_burst_weight or 0
            local lowMaxW = (profile and tonumber(profile.low_maxhit_bonus))
                or cfg.micro_kind_low_maxhit_weight or 0
            kindBonus = (cfg.micro_kind_weight or 0) * (kind / denom)
                + zeroW * zeroRate
                + missW * missRate
                + lowW * lowDamageRate
                + lowBurstW * lowBurstRate
                + lowMaxW * lowMaxHitRate
            local protect = 1
            local hpRatio = context and tonumber(context.player_hp_ratio)
            if hpRatio and hpRatio <= (cfg.micro_kind_low_hp_threshold or 0.5) then
                protect = protect * (cfg.micro_kind_low_hp_protect or 1.5)
            end
            if context and context.heal_focus then
                protect = protect * (cfg.micro_kind_heal_protect or 1.3)
            end
            if context and context.player_react then
                protect = protect * (cfg.micro_kind_react_protect or 1.2)
            end
            kindBonus = kindBonus * protect
        end
        -- 有伤害学习细化评分（仅恶意阶段，与善良评分对称）：多维组合 + 玩家状态倍率
        local damageBonus = 0
        if orientation > 0 then
            local denom = samples + prior
            local hits = (tonumber(item.entry.hits) or 0) * df
            local bursts = (tonumber(item.entry.bursts) or 0) * df
            local heavy = (tonumber(item.entry.heavy_hits) or 0) * df
            local maxHit = (tonumber(item.entry.max_hit) or 0) * df
            local damage = (tonumber(item.entry.player_loss) or 0) * df / denom
            local kind = (tonumber(item.entry.kind_weight) or 0) * df
            local zeroRate = math.max(0, samples - hits) / denom
            local hitRate = hits / denom
            local burstRate = samples > 0 and (bursts / samples) or 0
            local heavyRate = heavy / denom
            local damageRef = tonumber(cfg.micro_kind_damage_ref) or 0.15
            local damageRatio = damageRef > 0 and math.min(1, damage / damageRef) or 0
            local maxRef = tonumber(cfg.micro_kind_maxhit_ref) or 0.30
            local maxRatio = maxRef > 0 and math.min(1, maxHit / maxRef) or 0
            damageBonus = (cfg.micro_damage_avg_weight or 0.6) * damageRatio
                + (cfg.micro_damage_burst_weight or 0.6) * burstRate
                + (cfg.micro_damage_heavy_weight or 0.6) * heavyRate
                + (cfg.micro_damage_maxhit_weight or 0.5) * maxRatio
                + (cfg.micro_damage_hitrate_weight or 0.4) * hitRate
                - (cfg.micro_damage_zero_penalty or 0.8) * zeroRate
                - (cfg.micro_damage_kind_penalty or 0.6) * (kind / denom)
            local mult = 1
            local hpRatio = context and tonumber(context.player_hp_ratio)
            if hpRatio and hpRatio <= (cfg.micro_damage_low_hp_threshold or 0.5) then
                mult = mult * (cfg.micro_damage_low_hp_mult or 1.4)
            end
            if context and context.heal_focus then
                mult = mult * (cfg.micro_damage_heal_mult or 1.3)
            end
            if context and context.player_react then
                mult = mult * (cfg.micro_damage_react_mult or 1.2)
            end
            -- 灼烧类技能只记为特殊技能权重（burn_weight），不参与出招评分；
            -- 善良命中招式模糊边界（恶意池中温和保留“命中但无伤”招式）
            damageBonus = damageBonus * mult
            kindBonus = (cfg.micro_kind_cross_weight or 0.6) * math.min(1, kind / denom)
        end
        local value = math.exp(strength * (orientation * benefit - cost + kindBonus + damageBonus) - penalty)
        values[i] = value
        sum = sum + value
    end

    local invN = 1 / n
    local invSum = (sum > 0 and sum == sum) and (1 / sum) or nil
    local exploration = opts.exploration
        or (profile and profile.exploration)
        or cfg.micro_exploration or 0.3
    local expMin = cfg.micro_exploration_min or 0.05
    if opts.exploration then expMin = 0.05 end -- effectiveExploration 已按阶段下限钳制
    if expMin < 0.05 then expMin = 0.05 end
    exploration = clamp(exploration, expMin, 1.0)
    -- 先保留探索，再对最终概率做上限
    for i = 1, n do
        local p = invSum and (values[i] * invSum) or invN
        weights[i] = exploration * invN + (1 - exploration) * p
    end

    -- 灼烧标签特殊技能：不改评分权重；仅当玩家当前没有持续掉血异常状态时，
    -- 在最终出招概率上绝对 +micro_burn_prob_bonus（从其他候选按比例扣除）
    local taggedCount, taggedSum = 0, 0
    for i = 1, n do
        if (tonumber(list[i].entry.burn_weight) or 0) > 0 then
            taggedCount = taggedCount + 1
            taggedSum = taggedSum + weights[i]
        end
    end
    local probBonus = tonumber(cfg.micro_burn_prob_bonus) or 0.05
    local dotActive = context and context.dot_active == true
    if taggedCount > 0 and taggedCount < n and probBonus > 0 and not dotActive then
        local otherSum = 1 - taggedSum
        if otherSum > 0 then
            local add = probBonus
            if add * taggedCount > otherSum then add = otherSum / taggedCount end
            local scaleOthers = (1 - add * taggedCount) / otherSum
            for i = 1, n do
                if (tonumber(list[i].entry.burn_weight) or 0) > 0 then
                    weights[i] = weights[i] + add
                else
                    weights[i] = weights[i] * scaleOthers
                end
            end
        end
    end

    local cap = cfg.micro_max_pick_prob or 1
    if cap > 0 and cap < 1 then
        local maxWeight = 0
        for i = 1, n do
            if weights[i] > maxWeight then maxWeight = weights[i] end
        end
        if maxWeight > cap then
            local lambda = (maxWeight - cap) / (maxWeight - 1 / n)
            lambda = clamp(lambda, 0, 1)
            for i = 1, n do
                weights[i] = (1 - lambda) * weights[i] + lambda / n
            end
        end
    end

    local r, acc = math.random(), 0
    local chosen = list[n]
    for i = 1, n do
        acc = acc + weights[i]
        if r <= acc then
            chosen = list[i]
            break
        end
    end
    return chosen
end

-- 按可选过滤函数筛选候选（返回 true 表示允许作为 B）
local function filterCandidates(list, filter)
    if not filter then return list end
    local n = #list
    -- 常见路径：没有候选被过滤时直接复用原列表，避免每次选招都新建候选表。
    for i = 1, n do
        if not filter(list[i].fsm) then
            local out = {}
            for j = 1, n do
                local item = list[j]
                if filter(item.fsm) then out[#out + 1] = item end
            end
            return out
        end
    end
    return list
end

-- 当前距离池软优先，近池可选近池+中池
local function normalizeDistance(d)
    if d == DIST_PLUS then return DIST_VERY_FAR end
    if d == DIST_NEAR or d == DIST_MID or d == DIST_FAR or d == DIST_VERY_FAR then return d end
    return DIST_NEAR
end

-- 距离段软化：当前段优先，同时允许相邻段候选，避免某段只学出少数几招就锁死
local ADJACENT_DISTANCES = {
    [DIST_NEAR] = { DIST_NEAR, DIST_MID },
    [DIST_MID] = { DIST_MID, DIST_NEAR, DIST_FAR },
    [DIST_FAR] = { DIST_FAR, DIST_MID, DIST_VERY_FAR },
    [DIST_VERY_FAR] = { DIST_VERY_FAR, DIST_FAR },
}

local function allowedDistances(current)
    current = normalizeDistance(current)
    return ADJACENT_DISTANCES[current] or { current }
end

local function copyEntry(entry)
    local out = {}
    for k, v in pairs(entry) do
        if k == "dir_weights" and type(v) == "table" then
            out.dir_weights = {}
            for dk, dv in pairs(v) do out.dir_weights[dk] = dv end
        else
            out[k] = v
        end
    end
    return out
end

local function mergeInto(dst, src)
    dst.samples = (dst.samples or 0) + (tonumber(src.samples) or 0)
    dst.hits = (dst.hits or 0) + (tonumber(src.hits) or 0)
    dst.player_loss = (dst.player_loss or 0) + (tonumber(src.player_loss) or 0)
    dst.monster_loss = (dst.monster_loss or 0) + (tonumber(src.monster_loss) or 0)
    dst.bursts = (dst.bursts or 0) + (tonumber(src.bursts) or 0)
    dst.burn_weight = (dst.burn_weight or 0) + (tonumber(src.burn_weight) or 0)
    local maxHit = tonumber(src.max_hit) or 0
    if maxHit > (tonumber(dst.max_hit) or 0) then dst.max_hit = maxHit end

    if type(src.dir_weights) == "table" then
        dst.dir_weights = dst.dir_weights or {}
        for dk, dv in pairs(src.dir_weights) do
            dst.dir_weights[dk] = (dst.dir_weights[dk] or 0) + (tonumber(dv) or 0)
        end
    end
end

-- 只取当前距离池
local function collectPool(row, dist, a_fsm, priority)
    local list = {}
    local pool = type(row) == "table" and row[dist] or nil
    if type(pool) ~= "table" then return list end

    for b, entry in pairs(pool) do
        if type(b) == "number" and type(entry) == "table" and b ~= a_fsm then
            list[#list + 1] = {
                fsm = b,
                entry = entry,
                priority = priority or 0,
            }
        end
    end
    return list
end

local function buildPickList(data, a_fsm, current)
    local row = data.entries[tostring(a_fsm)]
    if type(row) ~= "table" then return nil end
    local list, index = {}, {}
    for i, dist in ipairs(allowedDistances(current)) do
        local priority = (i == 1) and 1.0 or ((i == 2) and 0.5 or 0.25)
        for _, item in ipairs(collectPool(row, dist, a_fsm, priority)) do
            local prev = index[item.fsm]
            if not prev or item.priority > prev.priority then
                index[item.fsm] = item
            end
        end
    end
    for _, item in pairs(index) do list[#list + 1] = item end
    if #list == 0 then return nil end
    return list
end

local function buildGlobalList(data, current, minDamage)
    local list, index = {}, {}
    for i, dist in ipairs(allowedDistances(current)) do
        local priority = (i == 1) and 1.0 or ((i == 2) and 0.5 or 0.25)
        for a_fsm, row in pairs(data.entries) do
            local items = collectPool(row, dist, tonumber(a_fsm), priority)
            for _, item in ipairs(items) do
                if (tonumber(item.entry.player_loss) or 0) >= minDamage then
                    local prev = index[item.fsm]
                    if not prev then
                        index[item.fsm] = item
                    elseif item.priority > prev.priority then
                        index[item.fsm] = item
                    elseif item.priority == prev.priority then
                        if not prev.merged then
                            prev.entry = copyEntry(prev.entry)
                            prev.merged = true
                        end
                        mergeInto(prev.entry, item.entry)
                    end
                end
            end
        end
    end
    for _, item in pairs(index) do list[#list + 1] = item end
    return list
end

-- 按 data.version 失效的候选缓存；observe 会使 version+1，setConfig 清空全部缓存
function Pool:pickCache(data, mon_id)
    local ver = data.version or 0
    local c = self._pick_cache[mon_id]
    if not c or c.ver ~= ver then
        c = { ver = ver, by_a = {}, global = {} }
        self._pick_cache[mon_id] = c
    end
    return c
end

-- 记录一次选招：用于多样性冷却与自适应探索（只存内存）
function Pool:rememberPick(mon_id, fsm, now)
    local recent = self.recent[mon_id]
    if not recent then
        recent = {}
        self.recent[mon_id] = recent
    end
    recent[fsm] = now
    local hist = self.history[mon_id]
    if not hist then
        hist = {}
        self.history[mon_id] = hist
    end
    hist[#hist + 1] = fsm
    local win = self.config.micro_adaptive_window or 12
    if win < 1 then win = 1 end
    while #hist > win do table.remove(hist, 1) end
end

-- 有效探索率：阶段基础值 + 最近同招占比过高时的自适应加成，并钳制在下限/上限内
function Pool:effectiveExploration(mon_id, profile)
    local cfg = self.config
    local base = (profile and profile.exploration) or cfg.micro_exploration or 0.3
    if cfg.micro_adaptive_exploration ~= false then
        local hist = self.history[mon_id]
        local n = hist and #hist or 0
        local minHist = cfg.micro_adaptive_min_history or 4
        if n >= minHist then
            local counts, top = {}, 0
            for i = 1, n do
                local b = hist[i]
                local c = (counts[b] or 0) + 1
                counts[b] = c
                if c > top then top = c end
            end
            local share = top / n
            if share > 0.5 then
                base = base + (cfg.micro_adaptive_boost or 0.2) * (share - 0.5) / 0.5
            end
        end
    end
    local lo = cfg.micro_exploration_min or 0.05
    local profileExplore = profile and tonumber(profile.exploration)
    if profileExplore and profileExplore >= 0.05 and profileExplore < lo then
        lo = profileExplore -- 阶段显式值优先于全局硬下限
    end
    local hi = cfg.micro_exploration_max or 1.0
    if lo < 0.05 then lo = 0.05 end
    if hi > 1.0 then hi = 1.0 end
    if hi < lo then hi = lo end
    return clamp(base, lo, hi)
end

-- 统一选招入口：计算自适应探索率、多样性惩罚后调用 pickWeighted 并记录本次选择
function Pool:chooseFrom(mon_id, list, profile, context, now)
    now = now or os.time()
    local chosen = pickWeighted(self.config, list, profile, context, {
        exploration = self:effectiveExploration(mon_id, profile),
        recent = self.recent[mon_id],
        now = now,
    })
    if not chosen then return nil end
    self:rememberPick(mon_id, chosen.fsm, now)
    return chosen
end

-- 跨距离池试招：从该 A 其他距离池里取一个当前候选之外的已知 B，小概率强制探索
function Pool:pickUnsampled(mon_id, a_fsm, list, filter)
    local data = self:load(mon_id)
    local row = data.entries[tostring(a_fsm)]
    if type(row) ~= "table" then return nil end
    local present = {}
    if list then
        for i = 1, #list do present[list[i].fsm] = true end
    end
    local choices, seen = {}, {}
    for _, pool in pairs(row) do
        if type(pool) == "table" then
            for b, entry in pairs(pool) do
                if type(b) == "number" and type(entry) == "table"
                    and b ~= a_fsm and not present[b] and not seen[b]
                    and (not filter or filter(b)) then
                    seen[b] = true
                    choices[#choices + 1] = { fsm = b, entry = entry }
                end
            end
        end
    end
    if #choices == 0 then return nil end
    local item = choices[math.random(#choices)]
    return item.fsm, item.entry
end

function Pool:pick(mon_id, a_fsm, profile, context, filter)
    local data = self:load(mon_id)
    --[[ [隔离：空伤害池] 选招不再按 no_damage 池排除 A
    if self.config.micro_skip_nonattack ~= false then
        local noDamage = data.no_damage
        if type(noDamage) == "table" and noDamage[a_fsm] ~= nil then return nil end
    end
    --]]
    local current = normalizeDistance(context and context.distance or DIST_NEAR)
    local cache = self:pickCache(data, mon_id)
    local key = tostring(a_fsm) .. "|" .. current
    local list = cache.by_a[key]
    if list == nil then
        list = buildPickList(data, a_fsm, current) or false
        cache.by_a[key] = list
    end
    if not list then return nil end
    local candidates = filterCandidates(list, filter)
    if #candidates == 0 then return nil end
    local now = os.time()
    local chance = tonumber(self.config.micro_unsampled_chance) or 0
    if chance > 0 and math.random() < chance then
        local b, entry = self:pickUnsampled(mon_id, a_fsm, list, filter)
        if b then
            self:rememberPick(mon_id, b, now)
            return b, entry
        end
    end
    local chosen = self:chooseFrom(mon_id, candidates, profile, context, now)
    if not chosen then return nil end
    return chosen.fsm, chosen.entry
end

-- 当前 A 在该池是否已有历史条目（任一距离池有 B 记录即可）
function Pool:hasA(mon_id, a_fsm)
    if type(a_fsm) ~= "number" then return false end
    local data = self:load(mon_id)
    local row = data.entries[tostring(a_fsm)]
    return type(row) == "table" and next(row) ~= nil
end

-- A 白名单（伤害动作 vs 待机动作，类似飞行白名单的 air/ground + min_samples + ratio）
function Pool:aACounts(mon_id, a_fsm)
    if type(a_fsm) ~= "number" then return 0, 0 end
    local data = self:load(mon_id)
    local key = tostring(a_fsm)
    local dmg = tonumber(data.a_damage and data.a_damage[key]) or 0
    local idle = tonumber(data.a_idle and data.a_idle[key]) or 0
    return dmg, idle
end

function Pool:addADamage(mon_id, a_fsm)
    if type(a_fsm) ~= "number" then return end
    local data = self:load(mon_id)
    local key = tostring(a_fsm)
    if type(data.a_damage) ~= "table" then data.a_damage = {} end
    local step = tonumber(self.config.micro_a_damage_step) or 4
    if step <= 0 then step = 4 end
    local cap = tonumber(self.config.micro_a_damage_cap) or 52
    local value = (tonumber(data.a_damage[key]) or 0) + step
    if cap > 0 and value > cap then value = cap end
    data.a_damage[key] = value
    data.dirty = true
end

function Pool:addAIdle(mon_id, a_fsm)
    if type(a_fsm) ~= "number" then return end
    local data = self:load(mon_id)
    local key = tostring(a_fsm)
    if type(data.a_idle) ~= "table" then data.a_idle = {} end
    local step = tonumber(self.config.micro_a_idle_step) or 1
    if step <= 0 then step = 1 end
    local cap = tonumber(self.config.micro_a_idle_cap) or 51
    local value = (tonumber(data.a_idle[key]) or 0) + step
    if cap > 0 and value > cap then value = cap end
    data.a_idle[key] = value
    data.dirty = true
end

function Pool:aAllowed(mon_id, a_fsm)
    if self.config.micro_a_weight_gate == false then return true end
    local dmg, idle = self:aACounts(mon_id, a_fsm)
    local definite = dmg + idle
    local minS = tonumber(self.config.micro_a_min_samples) or 5
    if definite < minS then
        return self.config.micro_a_unknown_allow ~= false
    end
    return (dmg / definite) >= (tonumber(self.config.micro_a_ratio_threshold) or 0.5)
end

-- 善良权重（双向，类似 A 的伤害/待机权重）：
--   reason="hit"    命中但无直接伤害（已过滤 DoT）-> +micro_kind_hit_step
--   reason="damage" 造成直接伤害                    -> -micro_kind_damage_step
-- 结果限制在 [0, micro_kind_weight_cap]；A->B 的 B 权重，供善良阶段代理选招使用。
function Pool:addKindWeight(mon_id, a_fsm, b_fsm, context, reason)
    if type(a_fsm) ~= "number" or type(b_fsm) ~= "number" then return end
    local data = self:load(mon_id)
    local key = tostring(a_fsm)
    local row = data.entries[key]
    if type(row) ~= "table" then
        row = {}
        data.entries[key] = row
    end
    local dist = normalizeDistance(context and context.distance or DIST_NEAR)
    local pool = row[dist]
    if type(pool) ~= "table" then
        pool = {}
        row[dist] = pool
    end
    local entry = pool[b_fsm]
    if type(entry) ~= "table" then
        entry = {
            samples = 0, hits = 0, player_loss = 0,
            monster_loss = 0, bursts = 0, max_hit = 0, burn_weight = 0,
            -- 连招段唯一 ID，学习创建时固定并持久化
            id = SkillUtil.comboId(mon_id, a_fsm, b_fsm),
        }
        pool[b_fsm] = entry
    end
    local now = os.time()
    local halfLife = self.config.micro_sample_half_life or 0
    if entry.samples then
        local f = decayFactor(entry, now, halfLife)
        if f < 1 then decayEntry(entry, f) end
    end
    entry.updated = now
    local cfg = self.config
    local cur = tonumber(entry.kind_weight) or 0
    local step, isDamage
    if reason == "damage" then
        step = tonumber(cfg.micro_kind_damage_step) or 1
        isDamage = true
        cur = cur - step
    else
        step = tonumber(cfg.micro_kind_hit_step) or 1
        cur = cur + step
    end
    if cur < 0 then cur = 0 end
    local cap = tonumber(cfg.micro_kind_weight_cap) or 51
    if cap > 0 and cur > cap then cur = cap end
    entry.kind_weight = cur
    data.version = (data.version or 0) + 1
    data.dirty = true
    if isDamage then
        self.log:info("micro_kind",
            "[单招] 善良权重-%d 当前招=%s→接续招=%s（造成直接伤害） 距离=%s",
            step, tostring(a_fsm), tostring(b_fsm), context and context.distance or "?")
    else
        self.log:info("micro_kind",
            "[单招] 善良权重+%d 当前招=%s→接续招=%s（命中但无直接伤害） 距离=%s",
            step, tostring(a_fsm), tostring(b_fsm), context and context.distance or "?")
    end
end

-- 全局兜底：当前距离池软优先
function Pool:pickGlobal(mon_id, exclude_fsm, profile, context, filter)
    local data = self:load(mon_id)
    --[[ [隔离：空伤害池] 全局兜底不再按 no_damage 池排除 A
    if self.config.micro_skip_nonattack ~= false then
        local noDamage = data.no_damage
        if type(noDamage) == "table" and noDamage[exclude_fsm] ~= nil then return nil end
    end
    --]]
    local cfg = self.config
    local minDamage = cfg.micro_fallback_min_damage or 0.1
    local current = normalizeDistance(context and context.distance or DIST_NEAR)
    local cache = self:pickCache(data, mon_id)
    local all = cache.global[current]
    if all == nil then
        all = buildGlobalList(data, current, minDamage)
        cache.global[current] = all
    end
    if #all == 0 then return nil end
    local list = all
    local needFilter = false
    for i = 1, #all do
        local fsm = all[i].fsm
        if fsm == exclude_fsm or (filter and not filter(fsm)) then
            needFilter = true
            break
        end
    end
    if needFilter then
        list = {}
        for i = 1, #all do
            local item = all[i]
            if item.fsm ~= exclude_fsm and (not filter or filter(item.fsm)) then
                list[#list + 1] = item
            end
        end
        if #list == 0 then return nil end
    end
    local chosen = self:chooseFrom(mon_id, list, profile, context)
    if not chosen then return nil end
    return chosen.fsm, chosen.entry
end

-- 伤害一致性校验：同一 A→B 条目的直接命中伤害应稳定在 ±tolerance 内。
-- 最近 samples 次命中中，若有 >=bad 次与窗口基准（首个样本）偏差超过 tolerance，判定为数据错误：
--   * 清空该条目的校验窗口；
--   * 将该 A 重新视为过渡动作（由过渡池逻辑重新判定攻击还是待机）；
--   * 清零该 A 的攻击/待机权重。
-- 返回 true 表示本次样本异常，调用方可跳过复读 / 不把脏样本写入学习池。
function Pool:noteHitDamage(mon_id, a_fsm, b_fsm, rawP)
    local cfg = self.config
    if cfg.micro_damage_consistency_enabled == false then return false end
    if type(a_fsm) ~= "number" or type(b_fsm) ~= "number" then return false end
    rawP = tonumber(rawP) or 0
    if rawP < (cfg.micro_hit_threshold or 0.02) then return false end
    local n = tonumber(cfg.micro_damage_consistency_samples) or 5
    if n < 2 then return false end

    local perMon = self._damage_windows
    if not perMon then
        perMon = {}
        self._damage_windows = perMon
    end
    local byA = perMon[mon_id]
    if not byA then
        byA = {}
        perMon[mon_id] = byA
    end
    local byB = byA[a_fsm]
    if not byB then
        byB = {}
        byA[a_fsm] = byB
    end
    local win = byB[b_fsm]
    if not win then
        win = { samples = {}, count = 0, pos = 0, ref = 0 }
        byB[b_fsm] = win
    end
    local count = win.count
    if count < n then
        if count == 0 then win.ref = rawP end
        count = count + 1
        win.count = count
        win.samples[count] = rawP
    else
        local pos = (win.pos % n) + 1
        win.pos = pos
        win.samples[pos] = rawP
    end
    if count < n then return false end

    local vals = win.samples
    -- 以本轮窗口首个命中伤害为固定基准，统计窗口内偏差超过 tolerance 的次数
    local ref = win.ref
    if ref <= 0 then return false end
    local tol = tonumber(cfg.micro_damage_consistency_tolerance) or 0.05
    local limit = ref * tol
    local bad = 0
    for i = 1, n do
        local d = vals[i] - ref
        if d < 0 then d = -d end
        if d > limit then bad = bad + 1 end
    end
    local badNeeded = tonumber(cfg.micro_damage_consistency_bad) or 3
    if bad < badNeeded then return false end

    -- 数据异常：清空校验窗口，等待下一轮重新统计
    win.count = 0
    win.pos = 0
    win.ref = 0

    -- 重新视为过渡招式（先走过渡池，后续由其逻辑决定移出为攻击还是保留为待机）
    local tp = self.transition_pool
    if tp and tp.markTransition then
        tp:markTransition(mon_id, a_fsm)
    end
    -- 清零该 A 的攻击/待机权重，重新判定攻击还是待机
    local data = self:load(mon_id)
    local aKey = tostring(a_fsm)
    local changed = false
    if data.a_damage and (tonumber(data.a_damage[aKey]) or 0) > 0 then
        data.a_damage[aKey] = 0
        changed = true
    end
    if data.a_idle and (tonumber(data.a_idle[aKey]) or 0) > 0 then
        data.a_idle[aKey] = 0
        changed = true
    end
    if changed then data.dirty = true end

    if self.log then
        self.log:info("micro_damage_error_" .. tostring(mon_id) .. "_" .. aKey,
            "[单招] 伤害数据异常 当前招=%s→接续招=%s：%d 次命中中 %d 次偏差>%.0f%%（基准=%.3f），重新视为过渡动作",
            aKey, tostring(b_fsm), n, bad, tol * 100, ref)
    end
    return true
end

-- 灼烧/中毒等持续伤害（DoT）识别记录：只登记“首次出现的第一招”。
-- 当前距离池已有该 A→B 条目则立即 +burn_weight；否则暂存，等该条目下次学习写入时归属。
function Pool:logBurn(mon_id, a_fsm, b_fsm, entry, context)
    if not self.log then return end
    self.log:info("micro_burn_" .. tostring(mon_id) .. "_" .. tostring(a_fsm) .. "_" .. tostring(b_fsm),
        "[单招] 灼烧技能 +%d 连招段ID=%s 当前招=%s→接续招=%s 距离=%s",
        tonumber(entry.burn_weight) or 0,
        tostring(entry.id or SkillUtil.comboId(mon_id, a_fsm, b_fsm)),
        tostring(a_fsm), tostring(b_fsm),
        context and context.distance or "?")
end

function Pool:noteBurnOnset(mon_id, a_fsm, b_fsm, context)
    if type(a_fsm) ~= "number" or type(b_fsm) ~= "number" then return end
    local data = self:load(mon_id)
    local dist = normalizeDistance(context and context.distance or DIST_NEAR)
    local row = data.entries[tostring(a_fsm)]
    local pool = type(row) == "table" and row[dist] or nil
    local entry = type(pool) == "table" and pool[b_fsm] or nil
    if type(entry) == "table" then
        entry.burn_weight = (tonumber(entry.burn_weight) or 0) + 1
        data.version = (data.version or 0) + 1
        data.dirty = true
        self:logBurn(mon_id, a_fsm, b_fsm, entry, context)
        return
    end
    local pending = self._pending_burn
    if not pending then
        pending = {}
        self._pending_burn = pending
    end
    local list = pending[mon_id]
    if not list then
        list = {}
        pending[mon_id] = list
    end
    local key = tostring(a_fsm) .. "-" .. tostring(b_fsm)
    local item = list[key]
    if not item then
        item = { a = a_fsm, b = b_fsm, count = 0, dist = dist }
        list[key] = item
    end
    item.count = item.count + 1
    item.dist = dist
end

-- 一次拦截窗口的奖惩：命中率 + 伤害 + 高爆发 + 范围/大伤害
function Pool:observe(mon_id, a_fsm, b_fsm, player_loss, monster_loss, confidence, context, source)
    confidence = confidence or 1
    if confidence <= 0 then return end
    local rawP = self.core.clamp(tonumber(player_loss) or 0, 0, 1)
    local rawM = self.core.clamp(tonumber(monster_loss) or 0, 0, 1)
    local p = rawP * confidence
    local m = rawM * confidence
    local burst = rawP >= (self.config.micro_burst_threshold or 0.15) and 1 or 0
    local heavy = rawP >= (self.config.micro_heavy_threshold or 0.25) and 1 or 0
    local hit
    if source == "observe" then
        hit = rawP > 0 and 1 or 0
    else
        hit = rawP >= (self.config.micro_hit_threshold or 0.02) and 1 or 0
    end
    if source == "observe" and rawP <= 0 then return nil end
    -- 观察来源的 A 命中权重由 Main:recordObservedState 统一累计（与 A->B 是否入池解耦）；
    -- 微执行器窗口等其他来源仍在这里累计。
    if hit > 0 and source ~= "observe" then
        self:addADamage(mon_id, a_fsm)
    end

    local data = self:load(mon_id)
    local key = tostring(a_fsm)
    local row = data.entries[key]
    if type(row) ~= "table" then
        row = {}
        data.entries[key] = row
    end

    local dist = normalizeDistance(context and context.distance or DIST_NEAR)
    -- 只记录到本次实际发生的距离池；不删除、不移动其他距离池的同名 B
    local pool = row[dist]
    if type(pool) ~= "table" then
        if hit <= 0 then return nil end
        pool = {}
        row[dist] = pool
    end
    local entry = pool[b_fsm]
    if type(entry) ~= "table" then
        if hit <= 0 then return nil end
        entry = {
            samples = 0, hits = 0, player_loss = 0,
            monster_loss = 0, bursts = 0, max_hit = 0, burn_weight = 0,
            -- 连招段唯一 ID，学习创建时固定并持久化
            id = SkillUtil.comboId(mon_id, a_fsm, b_fsm),
        }
        pool[b_fsm] = entry
    end

    -- 认领之前待归属的 DoT 首次招式（若有）：写入当前条目
    local pending = self._pending_burn
    if pending then
        local list = pending[mon_id]
        if list then
            local pkey = tostring(a_fsm) .. "-" .. tostring(b_fsm)
            local item = list[pkey]
            if item then
                entry.burn_weight = (tonumber(entry.burn_weight) or 0) + (tonumber(item.count) or 1)
                list[pkey] = nil
                self:logBurn(mon_id, a_fsm, b_fsm, entry, context)
            end
        end
    end

    -- 写入新样本前先把旧样本衰减到当前时刻，再把这次样本按时间累积
    local now = os.time()
    local halfLife = self.config.micro_sample_half_life or 0
    if entry.samples then
        local f = decayFactor(entry, now, halfLife)
        if f < 1 then decayEntry(entry, f) end
    end
    entry.updated = now

    entry.samples = (entry.samples or 0) + confidence
    entry.hits = (entry.hits or 0) + hit
    entry.player_loss = (entry.player_loss or 0) + p
    entry.monster_loss = (entry.monster_loss or 0) + m
    entry.bursts = (entry.bursts or 0) + burst
    entry.heavy_hits = (entry.heavy_hits or 0) + heavy
    if p > (entry.max_hit or 0) then entry.max_hit = p end
    if source == "observe" then
        entry.observe_samples = (entry.observe_samples or 0) + confidence
        entry.observe_hits = (entry.observe_hits or 0) + hit
        entry.observe_p = (entry.observe_p or 0) + p
    end

    -- 方向只记录，不参与选招
    if context and context.direction then
        entry.dir_weights = entry.dir_weights or {
            front = 0, back = 0, left = 0, right = 0,
        }
        local delta = hit > 0 and 1 or -1
        entry.dir_weights[context.direction] =
            (entry.dir_weights[context.direction] or 0) + delta
    end

    --[[ [隔离：空伤害池] 命中不再移出 no_damage 池
    if hit > 0 then
        self:markDamaged(mon_id, a_fsm, "observe_a")
        self:markDamaged(mon_id, b_fsm, "observe_b")
    end
    --]]

    data.version = (data.version or 0) + 1

    data.dirty = true

    self.log:info("micro_learn",
        "[单招] 学习 连招段ID=%s 当前招=%s→接续招=%s | 玩家掉血=%.3f 怪物掉血=%.3f 命中=%d 方向=%s 距离=%s | 样本 %.1f",
        tostring(entry.id or SkillUtil.comboId(mon_id, a_fsm, b_fsm)),
        tostring(a_fsm), tostring(b_fsm), p, m, hit,
        LogText.directionName(context and context.direction),
        context and context.distance or "?",
        entry.samples)
    return entry
end

--[[ [隔离：空伤害池] 以下“无伤害记录/空伤害池”整块代码已注释隔离，回退旧选招逻辑
-- A 是否在学习字典里有伤害记录：
--   1) entries[A] 下的派生 B 曾经命中/造成过伤害；
--   2) 任意前驱下 B=A 的条目曾经命中/造成过伤害（A 作为招式本身打出过伤害）。
-- 仅看 hits/player_loss，samples>0 但从未命中的空招不算伤害记录。
function Pool:hasDamageRecord(mon_id, a_fsm)
    if type(a_fsm) ~= "number" then return false end
    local data = self:load(mon_id)
    local entries = data.entries
    if type(entries) ~= "table" then return false end

    local function hasDamage(entry)
        if type(entry) ~= "table" then return false end
        return (tonumber(entry.hits) or 0) > 0
            or (tonumber(entry.player_loss) or 0) > 0
    end

    local row = entries[tostring(a_fsm)]
    if type(row) == "table" then
        for _, pool in pairs(row) do
            if type(pool) == "table" then
                for _, entry in pairs(pool) do
                    if hasDamage(entry) then return true end
                end
            end
        end
    end

    for _, otherRow in pairs(entries) do
        if type(otherRow) == "table" then
            for _, pool in pairs(otherRow) do
                if type(pool) == "table" and hasDamage(pool[a_fsm]) then
                    return true
                end
            end
        end
    end
    return false
end

-- 空伤害池：记录没有任何伤害的 A 招式（[A] = true），作为被排除代理的合并安全池。
-- 旧安全池 entries 中没有任何伤害记录的 A 并入；有伤害记录的 A 移出。
function Pool:mergeNoDamage(mon_id)
    local data = self.cache[mon_id]
    if type(data) ~= "table" then return end
    if type(data.no_damage) ~= "table" then data.no_damage = {} end
    local noDamage = data.no_damage
    for key, row in pairs(data.entries or {}) do
        local a = tonumber(key)
        if a and type(row) == "table" then
            if self:hasDamageRecord(mon_id, a) then
                if noDamage[a] ~= nil then
                    noDamage[a] = nil
                    data.dirty = true
                end
            elseif noDamage[a] == nil then
                noDamage[a] = true
                data.dirty = true
            end
        end
    end
end

function Pool:isNoDamage(mon_id, a_fsm)
    if type(a_fsm) ~= "number" then return false end
    local data = self:load(mon_id)
    local noDamage = data.no_damage
    return type(noDamage) == "table" and noDamage[a_fsm] ~= nil
end

function Pool:markNoDamage(mon_id, a_fsm, reason)
    if type(a_fsm) ~= "number" then return false end
    local data = self:load(mon_id)
    if type(data.no_damage) ~= "table" then data.no_damage = {} end
    if data.no_damage[a_fsm] ~= nil then return false end
    data.no_damage[a_fsm] = true
    data.dirty = true
    self.log:info("micro_nodamage_" .. tostring(mon_id) .. "_" .. tostring(a_fsm),
        "[单招] 空伤害池加入 当前招=%d（%s）", a_fsm,
        LogText.reasonName(reason, LogText.word("无伤害", "no damage")))
    return true
end

function Pool:markDamaged(mon_id, a_fsm, reason)
    if type(a_fsm) ~= "number" then return false end
    local data = self:load(mon_id)
    local noDamage = data.no_damage
    if type(noDamage) ~= "table" or noDamage[a_fsm] == nil then return false end
    noDamage[a_fsm] = nil
    data.dirty = true
    self.log:info("micro_nodamage_remove_" .. tostring(mon_id) .. "_" .. tostring(a_fsm),
        "[单招] 空伤害池移除 当前招=%d（%s）", a_fsm,
        LogText.reasonName(reason, LogText.word("造成伤害", "damage")))
    return true
end
--]]

function Pool:stats(mon_id)
    local data = self:load(mon_id)
    local keys, candidates, samples = 0, 0, 0
    for _, row in pairs(data.entries) do
        keys = keys + 1
        for _, pool in pairs(row) do
            if type(pool) == "table" then
                for b, entry in pairs(pool) do
                    if type(b) == "number" and type(entry) == "table" then
                        candidates = candidates + 1
                        samples = samples + (tonumber(entry.samples) or 0)
                    end
                end
            end
        end
    end
    return { keys = keys, candidates = candidates, samples = samples }
end

return Pool
