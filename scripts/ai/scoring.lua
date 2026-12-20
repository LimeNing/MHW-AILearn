-- ai/scoring.lua
-- =============================================================================
-- 连招评分：把「一次观测到的动作序列」折算成可比较的分数
--
-- Top9 连招评分：伤害按 sqrt(长度) 稀释，叠加命中压力、命中率因子、
-- 单次大伤害倍率和致死奖励；旧的自伤惩罚与 DPS 项不再使用。
-- =============================================================================

local SkillUtil = require("ai.skill_util")

local Scoring = {}

function Scoring.key(sequence)
    if type(sequence) ~= "table" then return "" end
    return table.concat(sequence, "_")
end

function Scoring.clamp(v, lo, hi)
    if type(v) ~= "number" or v ~= v then return lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function round2(v)
    return math.floor(v * 100 + 0.5) / 100
end

-- 水平距离分档（1~7），用于战报与后续按距离选招
function Scoring.distanceBucket(d)
    if type(d) ~= "number" or d ~= d then return 0 end
    if d < 300 then return 1 end
    if d < 600 then return 2 end
    if d < 1000 then return 3 end
    if d < 1600 then return 4 end
    if d < 2400 then return 5 end
    if d < 3600 then return 6 end
    return 7
end

function Scoring.hpBucket(ratio)
    if type(ratio) ~= "number" or ratio ~= ratio then return 0 end
    if ratio <= 0 then return 0 end
    if ratio < 0.25 then return 1 end
    if ratio < 0.5 then return 2 end
    if ratio < 0.75 then return 3 end
    return 4
end

-- Top9 连招评分：
--   伤害 / sqrt(长度)，再乘高伤倍率、命中率因子、单次大伤害倍率
--   combo 需要 total_p_loss / hits / len / max_hit / is_dead
function Scoring.compute(combo, config)
    if type(combo) ~= "table" then return 0 end
    local cfg = config or {}

    local p = tonumber(combo.total_p_loss) or 0
    if p < 0 then p = 0 end
    local len = tonumber(combo.len or combo.length)
        or (type(combo.sequence) == "table" and #combo.sequence)
        or 1
    local length_sqrt = math.sqrt(math.max(len, 1))
    local hits = tonumber(combo.hits or combo.total_combo_hits) or 0
    local max_hit = tonumber(combo.max_single_hit or combo.max_hit) or 0
    local any_dead = combo.is_dead == true or combo.is_any_dead == true

    local damage_threshold = cfg.score_damage_threshold or 0.80
    local high_multiplier
    if p >= 1.0 then
        high_multiplier = cfg.score_damage_bonus_max or 2.2
    elseif p >= damage_threshold then
        high_multiplier = cfg.score_damage_bonus_high or 2.0
    else
        high_multiplier = 1.0
    end

    local damage_score = (p / length_sqrt)
        * (cfg.score_damage_weight or 80)
        * high_multiplier
    local pressure_score = hits * (cfg.score_hit_count_weight or 20)
    local base_score = damage_score + pressure_score

    if p < damage_threshold then
        base_score = base_score * (cfg.score_low_damage_penalty or 0.85)
    end

    local exponent = hits / length_sqrt
    local hit_rate_factor = (cfg.score_hit_rate_base or 1.3) ^ exponent
    local min_hit_factor = cfg.score_min_hit_rate_factor or 0.5
    if hit_rate_factor < min_hit_factor then hit_rate_factor = min_hit_factor end

    local huge_factor = 1.0
    if max_hit >= (cfg.score_huge_damage_threshold or 0.25) then
        huge_factor = cfg.score_huge_damage_multiplier or 1.5
    end

    local kill_bonus = any_dead and (cfg.score_kill_bonus or 100) or 0
    local final_score = (base_score * hit_rate_factor * huge_factor) + kill_bonus
    return round2(final_score)
end

-- 贝叶斯收缩后的期望分：样本少 -> 靠近先验；样本多 -> 靠近实测
function Scoring.adjusted(score, samples, config)
    local cfg = config or {}
    local prior = cfg.prior_score or 0
    local weight = cfg.prior_weight or 0
    local n = samples or 1
    if n < 0 then n = 0 end
    local denom = n + weight
    if denom <= 0 then return round2(score or 0) end
    return round2(((score or 0) * n + prior * weight) / denom)
end

-- 序列里是否含禁止回放的动作
function Scoring.isReplayable(sequence, config)
    if type(sequence) ~= "table" then return false end
    local cfg = config or {}
    for i = 1, #sequence do
        if SkillUtil.isForbidden(cfg, sequence[i]) then return false end
    end
    return #sequence > 0
end

function Scoring.describe(combo, config)
    if type(combo) ~= "table" then return "?" end
    local seq = type(combo.sequence) == "table" and table.concat(combo.sequence, ">") or "?"
    return string.format(
        "%s | 分数 %.2f | 长度 %d | 命中 %d | 伤害 %.2f | 被打 %.2f | 时长 %.1fs | 致死 %s",
        seq,
        combo.score or 0,
        combo.len or (type(combo.sequence) == "table" and #combo.sequence) or 0,
        combo.hits or 0,
        combo.total_p_loss or 0,
        combo.total_m_loss or 0,
        combo.duration or 0,
        tostring(combo.is_dead and true or false)
    )
end

return Scoring
