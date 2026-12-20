-- ai/learner.lua
-- =============================================================================
-- 连招选择器：把「连招」当作老虎机的臂，用 UCB1 / epsilon-greedy 动态选择
--
-- 为什么需要它：
--   v5 的策略是「按历史最高分固定排序，永远打前 9 套」，
--   一旦版本变动、怪物 AI 改动，旧分数就失效，且没有探索机制。
--   v6 每次回放结束后把「实际收益」反馈给对应连招：
--       收益 = 玩家掉血比例 - 0.3 * 怪物掉血比例 + 致死加成
--   选择时在「历史期望」与「探索收益」之间折中。
-- =============================================================================

local Learner = {}
Learner.__index = Learner

local MAX_ARMS_PER_MONSTER = 400

function Learner.new(core, config, log)
    local self = setmetatable({}, Learner)
    self.core = core
    self.config = config
    self.log = log
    self.arms = {}    -- [mon_id] = { [key] = { trials, value } }
    self.totals = {}  -- [mon_id] = 总试验次数
    return self
end

function Learner:setConfig(config)
    self.config = config
end

function Learner:ensure(mon_id, key)
    local pool = self.arms[mon_id]
    if not pool then
        pool = {}
        self.arms[mon_id] = pool
    end
    local arm = pool[key]
    if not arm then
        arm = { trials = 0, value = 0 }
        pool[key] = arm
    end
    return arm
end

function Learner:priorMean()
    return (self.config.prior_score or 0) / 100
end

-- UCB1 指数；返回 index, mean
function Learner:index(mon_id, key)
    local cfg = self.config
    local arm = self:ensure(mon_id, key)
    local prior = cfg.arm_prior_trials or 0
    local total = arm.trials + prior
    if total < 1 then total = 1 end

    local mean = (arm.value + prior * self:priorMean()) / total
    local n = self.totals[mon_id] or 1
    if n < 1 then n = 1 end

    local explore = ((cfg.ucb_c or 0) / 100) * math.sqrt(math.log(n + 1) / total)
    return mean + explore, mean
end

function Learner:mean(mon_id, key)
    local cfg = self.config
    local arm = self:ensure(mon_id, key)
    if arm.trials <= 0 then return self:priorMean() end
    return arm.value / arm.trials
end

-- 回放结束后的反馈；reward 建议在 [-1, 1]
function Learner:record(mon_id, key, reward)
    if type(key) ~= "string" or key == "" then return end
    local cfg = self.config
    local decay = cfg.arm_decay or 1
    if decay <= 0 or decay > 1 then decay = 1 end

    local arm = self:ensure(mon_id, key)
    arm.trials = arm.trials * decay + 1
    arm.value = arm.value * decay + (reward or 0)

    self.totals[mon_id] = (self.totals[mon_id] or 0) + 1
end

-- candidates: { {key=..., score=..., combo=...}, ... }
function Learner:select(mon_id, candidates)
    local n = #candidates
    if n == 0 then return nil end
    if n == 1 then return candidates[1] end

    local cfg = self.config
    local mode = cfg.bandit or "ucb1"

    if mode == "epsilon" and math.random() < (cfg.epsilon or 0) then
        return candidates[math.random(n)]
    end

    local pool = self.arms[mon_id]
    if not pool then
        pool = {}
        self.arms[mon_id] = pool
    end
    local prior = cfg.arm_prior_trials or 0
    local priorMean = (cfg.prior_score or 0) / 100
    local totalN = self.totals[mon_id] or 1
    if totalN < 1 then totalN = 1 end
    local exploreBase = ((cfg.ucb_c or 0) / 100) * math.sqrt(math.log(totalN + 1))

    local best, best_index = nil, -math.huge
    for i = 1, n do
        local c = candidates[i]
        local key = c.key or ("c" .. i)
        local arm = pool[key]
        if not arm then
            arm = { trials = 0, value = 0 }
            pool[key] = arm
        end
        local idx
        if mode == "ucb1" then
            local total = arm.trials + prior
            if total < 1 then total = 1 end
            local mean = (arm.value + prior * priorMean) / total
            idx = mean + exploreBase / math.sqrt(total)
        elseif arm.trials <= 0 then
            idx = priorMean
        else
            idx = arm.value / arm.trials
        end
        -- 稳定 tie-break：策略分略作加权，避免同分时随机抖动
        idx = idx + (c.score or 0) * 0.00001
        if idx > best_index then
            best, best_index = c, idx
        end
    end
    return best
end

function Learner:export(mon_id)
    local out = {}
    local pool = self.arms[mon_id]
    if not pool then return out end
    for key, arm in pairs(pool) do
        out[key] = {
            trials = math.floor((arm.trials or 0) * 1000 + 0.5) / 1000,
            value = math.floor((arm.value or 0) * 1000 + 0.5) / 1000,
        }
    end
    return out
end

function Learner:import(mon_id, arms)
    if type(arms) ~= "table" then return end
    for key, arm in pairs(arms) do
        if type(key) == "string" and type(arm) == "table" then
            local a = self:ensure(mon_id, key)
            a.trials = tonumber(arm.trials) or 0
            a.value = tonumber(arm.value) or 0
            self.totals[mon_id] = (self.totals[mon_id] or 0) + a.trials
        end
    end
end

-- 代理单怪物臂数量，淘汰尝试次数最少的
function Learner:prune(mon_id, max)
    max = max or MAX_ARMS_PER_MONSTER
    local pool = self.arms[mon_id]
    if not pool then return end
    local count = self.core.tableCount(pool)
    if count <= max then return end

    local keys = {}
    for key in pairs(pool) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b)
        local ta = (pool[a] and pool[a].trials) or 0
        local tb = (pool[b] and pool[b].trials) or 0
        if ta ~= tb then return ta < tb end
        return tostring(a) < tostring(b)
    end)

    for i = 1, count - max do
        pool[keys[i]] = nil
    end
end

function Learner:stats(mon_id)
    local pool = self.arms[mon_id]
    if not pool then return { arms = 0, trials = 0 } end
    return { arms = self.core.tableCount(pool), trials = self.totals[mon_id] or 0 }
end

return Learner
