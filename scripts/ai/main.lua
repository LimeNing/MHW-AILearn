-- ai/main.lua
-- =============================================================================
-- v6 主控：装配各模块、处理热键与模式切换、驱动每帧采样
--
-- 模式：
--   learning  原生学习（Insert 开始/暂停学习，Delete 结算并进入代理出招）
--   fixed     代理出招（Delete 迭代出招/更新检查点，Home 代理退出→原生学习）
--   off       停用（仅配置，不提供热键）
--
-- 热键：
--   Insert  开始学习/暂停
--   Delete  原生学习=代理出招；代理出招=迭代出招
--   Home    代理退出→原生学习
--   F5      一键自动化学习并代理开关（默认关闭）
--   F6      显示/隐藏 MHW-AILearn 日志面板
--   F7      面板/日志中文与英文切换
--   F12     连招/单招模式切换
-- =============================================================================

local Core = require("ai.core")
local Store = require("ai.store")
local Scoring = require("ai.scoring")
local Learner = require("ai.learner")
local Miner = require("ai.miner")
local Policy = require("ai.policy")
local Executor = require("ai.executor")
local Adapter = require("ai.adapter")
local Report = require("ai.report")
local SkillUtil = require("ai.skill_util")
local LogText = require("ai.log_text")
local MonsterNames = require("ai.monster_names")

local Main = {}
Main.VERSION = Core.VERSION

function Main:initMicro(cfg)
    local okPool, Pool = pcall(require, "ai.micro_pool")
    local okMicro, Micro = pcall(require, "ai.micro_executor")
    if not (okPool and okMicro and type(Pool) == "table" and type(Micro) == "table") then
        self.log:error("micro", "单招模块加载失败: %s / %s", tostring(Pool), tostring(Micro))
        return false
    end
    self.micro_pool = Pool.new(Core, cfg, self.log)
    self.micro = Micro.new(Core, cfg, self.log, self.adapter, self.micro_pool,
        function(mon_id) return self:microSeed(mon_id) end)
    -- 飞行技能池：与普通安全池同结构，按四段距离（0_1000/1000_1800/1800_2800/2800_4000）+ 4000_plus 记录飞行样本
    self.flying_pool = Pool.new(Core, cfg, self.log, "flying_skill")
    self.micro.flying_pool = self.flying_pool
    self.micro.isFlyingFn = function(mon) return self:isFlyingMonster(mon) end
    self.micro.isLearningRangeFn = function(mon) return self:inLearningRange(mon) end
    if self.transition_pool then self.micro.transition_pool = self.transition_pool end
    if self.flying_whitelist then self.micro.flying_whitelist = self.flying_whitelist end
    self.micro.flying_trace = self.flying_trace
    self.executor.microBridge = function(mon, player, a_fsm, now)
        if not self.micro then return nil end
        return self.micro:bridge(mon, player, a_fsm, now)
    end
    return true
end

-- 只把连招里的招式当作“候选种子”，不恢复任何连招序列
function Main:microSeed(mon_id)
    local d = self.data[mon_id]
    if not d and self.store:exists(mon_id) then
        d = self:getData(mon_id)
    end
    local ver = d and (d.version or 0) or 0
    local cached = self.micro_seed_cache and self.micro_seed_cache[mon_id]
    if cached and cached.ver == ver then
        return cached.list
    end
    local raw = {}
    for _, combo in pairs(d and d.combos or {}) do
        if type(combo) == "table" then
            for _, fsm in ipairs(combo.sequence or {}) do
                if type(fsm) == "number" then raw[#raw + 1] = fsm end
            end
        end
    end
    local out = SkillUtil.unique(raw)
    if self.micro_seed_cache then
        self.micro_seed_cache[mon_id] = { ver = ver, list = out }
    end
    return out
end

function Main:init()
    local ok, err = xpcall(function() self:doBoot() end, debug.traceback)
    if not ok then
        Core.logBilingual(1,
            "[MHW-AILearn] 启动失败: " .. tostring(err),
            "[MHW-AILearn] Startup failed: " .. tostring(err))
        if type(MHW_AILearn_ReportError) == "function" then
            MHW_AILearn_ReportError("启动失败: " .. tostring(err))
        end
        return false
    end
    self.ready = true
    return true
end

-- 四种模式状态：原生/迭代 × 单招/连招
function Main:modeStateKey()
    if self.mode == "off" then return "off" end
    local single = self.micro and self.micro.enabled
    if self.mode == "fixed" then
        return single and "iterative_single" or "iterative_combo"
    end
    return single and "native_single" or "native_combo"
end

function Main:doBoot()
    local cfg = require("ai.config")
    cfg.persist_to_disk = cfg.persist_to_disk == true
    Core.diskEnabled = cfg.persist_to_disk
    _G.MHW_AILearn_DiskEnabled = cfg.persist_to_disk
    self.config = cfg
    self.mode = cfg.mode or "learning"
    pcall(math.randomseed, os.time())
    self.learning = false
    self.pendingInsertAt = nil -- 地图切换后延迟自动切换学习状态的时间点
    self.pendingDeleteAt = nil -- 地图切换后延迟自动执行 Del 的时间点
    self.frame = 0
    self.last_key = 0
    self.last_cleanup = 0
    self.data = {}
    self.alive = {}
    self.key_state = {}
    -- 热键轮询直接走 C 接口，避免每帧经过 adapter->keypad->pcall 的多次 Lua 调用。
    self.rawKeyCheck = (type(MHW_AILearn_CheckKeyIsPressed) == "function")
        and MHW_AILearn_CheckKeyIsPressed or false
    -- 批量热键接口：一次 C++ 调用读取多个按键（无该接口时回退逐个 rawKeyCheck）
    self.rawKeyCheckMask = (type(MHW_AILearn_CheckKeysMask) == "function")
        and MHW_AILearn_CheckKeysMask or false
    self.rawKeyEdgeMask = (type(MHW_AILearn_CheckKeysEdgeMask) == "function")
        and MHW_AILearn_CheckKeysEdgeMask or false
    self.last_map = nil
    self.last_monsters = {}
    self.guard_log = {}     -- ptr..reason -> 上次打印时间
    self.policy_logged = {} -- mon_id -> 是否已打印策略就绪
    self.learning_in_fixed = false -- 固化模式下边代理边学习的开关
    self.auto_proxy_learning = cfg.auto_proxy_learning ~= false -- F5 热开关：换图后自动学习+延迟自动代理
    self.observe_states = {} -- 单招学习模式：ptr -> A->B 滚动段
    self.observe_gates = {}  -- ptr -> 学习观察范围滞回门（>7000 关闭，<2000 才恢复）
    self.micro_seed_cache = {} -- mon_id -> { ver, list }，避免每次 seedPick 遍历全部连招
    self._micro_monsters = {} -- microFrame 复用的怪物数组（避免每帧分配）
    self._exec_monsters = {}  -- executorFrame 复用的怪物数组
    self.repeat_seen = {}   -- ptr -> 已观察到的复读序号
    self.last_status = 0
    self.party_tick_frame = nil
    self.party_ok = false
    self.party_micro_acc = 0
    self.party_sample_acc = 0
    self.party_micro_direct_acc = 0
    self.party_sample_direct_acc = 0
    self.town_silent = false -- 据点/营地 4 张地图静默门是否激活
    self._town_quiet = false -- 已通知 C++ 暂停钩子重试的营地静默状态

    self.core = Core
    self.clock = Core.newClock(cfg)
    self.log = Core.newLog(cfg)
    self.log:setClock(self.clock)

    self.store = Store.new(Core, cfg, self.log, self.clock)
    self.learner = Learner.new(Core, cfg, self.log)
    self.policy = Policy.new(Core, cfg, self.log)
    self.report = Report.new(Core, cfg, self.log)

    self.miner = Miner.new(Core, cfg, self.log)
    self.miner:setSink(function(combo) self:onCombo(combo) end)

    self.adapter = Adapter.new(Core, cfg, self.log, self.clock)
    self.adapter:setClock(self.clock)

    self.executor = Executor.new(Core, cfg, self.log, {
        setFSM = function(ptr, fsm) return self.adapter:setMonsterFSM(ptr, fsm) end,
        facePlayer = function(ptr) return self.adapter:facePlayer(ptr) end,
    }, function(mon_id, candidates) return self.learner:select(mon_id, candidates) end)
    self.executor:setClock(self.clock)
    self.executor.onAttempt = function(mon_id, key, reward, damage)
        self:onAttempt(mon_id, key, reward, damage)
    end

    self.adapter:init()

    -- 始终初始化单招池：即使独立单招学习关闭，连招的 10% A-B 桥梁也要用
    self:initMicro(cfg)

    -- 只读飞行追踪日志（第一步：只采集 fsm/高度/距离，不改学习与选招）
    local okTrace, FlyingTrace = pcall(require, "ai.flying_trace")
    if okTrace and type(FlyingTrace) == "table" then
        self.flying_trace = FlyingTrace.new(Core, cfg, self.log)
    else
        self.log:error("flying_trace", "飞行追踪模块加载失败: %s", tostring(FlyingTrace))
    end

    -- 飞行白名单在线推演（只统计/保存白名单，不改学习/选招）
    local okWL, FlyingWhitelist = pcall(require, "ai.flying_whitelist")
    if okWL and type(FlyingWhitelist) == "table" then
        self.flying_whitelist = FlyingWhitelist.new(Core, cfg, self.log)
        if self.flying_trace then self.flying_trace:setWhitelist(self.flying_whitelist) end
    else
        self.log:error("flying_whitelist", "飞行白名单模块加载失败: %s", tostring(FlyingWhitelist))
    end

    -- 通用动作学习池（当前仅过渡动作池使用；代理技能池已移除）
    local okAP, ActionPool = pcall(require, "ai.action_pool")
    if okAP and type(ActionPool) == "table" then
        -- 过渡动作池：记录没有命中/没有伤害的 A 动作，按怪物 id 分文件
        self.transition_pool = ActionPool.new(Core, cfg, self.log, {
            key = "transition",
            name = "过渡动作池",
            header = "MHW Transition Action Pool",
            listName = "transitions",
            dirConfigKey = "transition_pool_dir",
            defaultDir = "transition",
            enabledConfigKey = "transition_pool_enabled",
        })
    else
        self.log:error("action_pool", "动作学习池模块加载失败: %s", tostring(ActionPool))
    end
    if self.micro then
        self.micro.flying_whitelist = self.flying_whitelist
        self.micro.transition_pool = self.transition_pool
    end
    -- 飞行白名单与技能池共享过渡动作池：白名单排除过渡招式；伤害一致性异常时重置过渡状态
    if self.flying_whitelist then self.flying_whitelist.transition_pool = self.transition_pool end
    if self.micro_pool then self.micro_pool.transition_pool = self.transition_pool end
    if self.flying_pool then self.flying_pool.transition_pool = self.transition_pool end

    if cfg.register_probe_enabled or cfg.register_learning_enabled then
        local ok, Probe = pcall(require, "ai.register_probe")
        if ok and type(Probe) == "table" then
            self.probe = Probe.new(Core, cfg, self.log, self.adapter)
        else
            self.log:error("probe", "寄存器探测模块加载失败: %s", tostring(Probe))
        end
    end

    self.log:info("boot", "核心 v%s 已加载 | 模式=%s | 数据=%s",
        tostring(Core.VERSION), LogText.modeName(self:modeStateKey()), tostring(cfg.data_dir))
    self.log:info("boot", "热键: 'Insert' 开始学习/暂停 | 'Delete' 代理出招/迭代出招 | 'Home' 代理退出→原生学习 | 'F5' 一键自动化学习并代理 | 'F6' 日志面板 | 'F7' 中文/英文 Language切换 | 'F12' 连招/单招")
    if self.micro and self.micro.enabled then
        self.log:info("boot", "纯单招学习已启用：当前招→接续招 单步派生 | 安全池 %s/micro", tostring(cfg.data_dir))
    elseif self.micro then
        self.log:info("boot", "连招模式：每步约 1/10 概率使用单招 当前招-接续招 桥梁")
    end
    -- 预构建每帧调度派生配置，热路径直接读 self._hot
    self:hotConfig()
    self:applyPerfConfig(cfg)
end

-- -----------------------------------------------------------------------------
-- 数据访问
-- -----------------------------------------------------------------------------

function Main:getData(mon_id)
    local d = self.data[mon_id]
    if d then return d end

    d = self.store:loadMonster(mon_id) or self.store:defaultData(mon_id)
    self.data[mon_id] = d
    if d.arms then self.learner:import(mon_id, d.arms) end
    -- 连招评分公式升级后，重算旧库分数，避免旧分数与新 Top9 混排
    if d.score_version ~= 2 then
        for _, c in pairs(d.combos or {}) do
            if type(c) == "table" and type(c.sequence) == "table" then
                c.score = Scoring.compute(c, self.config)
                c.best_score = c.score
                c.avg_score = c.score
            end
        end
        d.score_version = 2
        d.version = (d.version or 0) + 1
        d.dirty = true
    end
    return d
end

function Main:getPolicy(mon_id)
    local d = self:getData(mon_id)
    local version = d.version or 0
    if not d.policy or (d.policy_version or -1) ~= version then
        d.policy = self.policy:build(mon_id, d)
        d.policy_version = version

        if not self.policy_logged[mon_id] then
            self.policy_logged[mon_id] = true
            if #d.policy.combos == 0 then
                self.log:info("policy_" .. mon_id,
                    "[%s] 策略为空：没有达到阈值的连招（先学习一轮，或降低 policy_min_score）", mon_id)
            else
                local starters = 0
                for _ in pairs(d.policy.starter_map or {}) do starters = starters + 1 end
                self.log:info("policy_" .. mon_id,
                    "[%s] 策略就绪：%d 组连招 / %d 个起手动作 / 安全池 %d 招",
                    mon_id, #d.policy.combos, starters, #d.policy.safe_pool)
            end
        end
    end
    return d.policy
end

function Main:pruneCombos(d)
    local max = self.config.max_combos_per_monster or 24
    local list = self.report:combosSorted(d)
    if #list <= max then return end
    for i = max + 1, #list do
        d.combos[list[i].key] = nil
    end
    -- 连招集合变了，策略缓存必须失效
    d.version = (d.version or 0) + 1
end

-- -----------------------------------------------------------------------------
-- 学习回调
-- -----------------------------------------------------------------------------

function Main:onCombo(combo)
    if type(combo) ~= "table" or type(combo.mon_id) ~= "string" then return end
    local d = self:getData(combo.mon_id)
    local key = combo.key
    local existing = d.combos[key]

    if not existing then
        d.combos[key] = {
            key = key,
            sequence = combo.sequence,
            len = combo.len,
            samples = 1,
            best_score = combo.score or 0,
            avg_score = combo.score or 0,
            score = Scoring.adjusted(combo.score or 0, 1, self.config),
            total_p_loss = combo.total_p_loss or 0,
            total_m_loss = combo.total_m_loss or 0,
            hits = combo.hits or 0,
            max_hit = combo.max_hit or 0,
            duration = combo.duration or 0,
            is_dead = combo.is_dead and true or false,
            first_seen = os.time(),
            last_seen = os.time(),
        }
    else
        existing.samples = (existing.samples or 1) + 1
        existing.best_score = math.max(existing.best_score or 0, combo.score or 0)
        existing.avg_score = (existing.avg_score or existing.best_score or 0) * 0.7
            + (combo.score or 0) * 0.3
        existing.score = Scoring.adjusted(existing.avg_score, existing.samples, self.config)
        existing.total_p_loss = (existing.total_p_loss or 0) * 0.7 + (combo.total_p_loss or 0) * 0.3
        existing.total_m_loss = (existing.total_m_loss or 0) * 0.7 + (combo.total_m_loss or 0) * 0.3
        existing.duration = (existing.duration or 0) * 0.7 + (combo.duration or 0) * 0.3
        existing.hits = math.max(existing.hits or 0, combo.hits or 0)
        existing.max_hit = math.max(existing.max_hit or 0, combo.max_hit or 0)
        existing.is_dead = existing.is_dead or (combo.is_dead and true or false)
        existing.last_seen = os.time()
    end

    d.version = (d.version or 0) + 1
    d.stats.hunts = d.stats.hunts or 0
    d.dirty = true

    self.log:info("learn_" .. combo.mon_id, "[%s] 学到连招 %s | 分 %.2f | 样本 %d",
        combo.mon_id, key, combo.score or 0, (d.combos[key] and d.combos[key].samples) or 1)
end

function Main:onAttempt(mon_id, key, reward, damage)
    self.learner:record(mon_id, key, reward)
    local d = self:getData(mon_id)
    d.stats.attempts = (d.stats.attempts or 0) + 1
    d.stats.damage = (d.stats.damage or 0) + (damage or 0)

    -- 固定模式强化：只更新已有连招的执行评分，不把强制动作当作新连招学习
    if self.mode == "fixed" and self.config.fixed_learning ~= false then
        local combo = d.combos[key]
        if type(combo) == "table" then
            local r = tonumber(reward) or 0
            local exec_score = 50 + 50 * r          -- reward -1..1 -> 0..100
            local base = tonumber(combo.score) or 0
            combo.exec_samples = (combo.exec_samples or 0) + 1
            combo.exec_avg = (combo.exec_avg or 0) * 0.7 + r * 0.3
            combo.score = self.core.clamp(base * 0.85 + exec_score * 0.15, -100, 200)
            combo.avg_score = self.core.clamp(
                (tonumber(combo.avg_score) or base) * 0.85 + exec_score * 0.15, -100, 200)
            combo.best_score = math.max(tonumber(combo.best_score) or 0, exec_score)
            combo.last_seen = os.time()
            d.version = (d.version or 0) + 1

            if self.config.fixed_verbose ~= false then
                self.log:info("fixed_learn_" .. mon_id,
                    "[%s] 固定强化 %s | 收益 %.2f | 分数 %.2f | 执行样本 %d",
                    mon_id, tostring(key), r, combo.score, combo.exec_samples)
            end
        end
    end

    d.dirty = true
end

-- -----------------------------------------------------------------------------
-- 采样主循环
-- -----------------------------------------------------------------------------

-- 单招学习模式：从原生/任意连招中提取命中过的 A->B
-- 把一段观察到的 A->B 写入普通/飞行安全池（不负责清理滚动状态）
-- 学习观察范围滞回门：距离 > max_observe_distance 后关闭，必须回到 < restore 距离才恢复。
-- 仅用于学习/观察（含过渡动作与 A 权重跟踪）；代理范围仍按 max_intercept_distance 简单判定。
function Main:inLearningRange(mon, dist)
    local maxD = self._obsMaxDist
    if not maxD then
        maxD = self.config.max_observe_distance or 7000
        self._obsMaxDist = maxD
        self._obsRestoreDist = self.config.max_observe_restore_distance or 2000
    end
    local d
    if dist == nil then
        if type(mon) == "table" then
            local raw = mon.party_distance
            if raw == nil then raw = mon.distance end
            d = type(raw) == "number" and raw or (tonumber(raw) or 0)
        else
            d = 0
        end
    elseif type(dist) == "number" then
        d = dist
    else
        d = tonumber(dist) or 0
    end
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then
        return d <= maxD
    end
    local gates = self.observe_gates
    if not gates then
        gates = {}
        self.observe_gates = gates
    end
    -- 内联 SkillUtil.rangeGate（每帧每怪热路径）：省一层函数调用与参数类型判断
    local gate = gates[mon.ptr]
    if not gate or gate.mon_id ~= mon.mon_id then
        gate = { mon_id = mon.mon_id, active = true }
        gates[mon.ptr] = gate
    end
    local restoreD = self._obsRestoreDist or 2000
    if gate.active then
        if maxD and d > maxD then gate.active = false end
    elseif d < restoreD then
        gate.active = true
    end
    return gate.active == true
end

function Main:recordObservedSegment(mon, a, b, p, m, ctx, flying, pool)
    if not (a and b and a ~= b and p and p > 0) then return false end
    -- B 也执行底层过滤，避免把禁止/特殊状态动作继续记入技能池
    if SkillUtil.isForbidden(self.config, b) or SkillUtil.isForbiddenTHK(self.config, b) then
        return false
    end
    -- 复用调用方已算好的飞行判定/池，避免每个距离段重复计算
    if flying == nil then flying = self:isFlyingMonster(mon) end
    pool = pool or self.micro_pool
    local skip = false
    if flying and self.flying_pool then
        if ctx and ctx.distance == "4000_plus" then
            skip = true
        else
            pool = self.flying_pool
        end
    end
    if skip then return false end
    pool:observe(mon.mon_id, a, b, p, m or 0,
        self.config.micro_observe_confidence or 0.25, ctx, "observe")
    self.log:info("observe_ab_" .. tostring(mon.mon_id),
        "[观察] 连招段ID=%s 当前招=%s→接续招=%s | 玩家掉血=%.3f 怪物掉血=%.3f 方向=%s 距离=%s%s",
        SkillUtil.comboId(mon.mon_id, a, b), tostring(a), tostring(b), p, m or 0,
        LogText.directionName(ctx and ctx.direction),
        ctx and ctx.distance or "?",
        flying and " 飞行池" or "")
    return true
end

-- 队伍受击距离：怪物到被击中队友（最近受害者）的距离，用于学习池距离归池
function Main:partyVictimDistance(mon, victims)
    if type(mon) ~= "table" then return nil end
    local best = nil
    for _, v in ipairs(victims or {}) do
        local vx, vz = tonumber(v.x), tonumber(v.z)
        if vx and vz then
            local dx = (tonumber(mon.x) or 0) - vx
            local dz = (tonumber(mon.z) or 0) - vz
            local d = math.sqrt(dx * dx + dz * dz)
            if not best or d < best then best = d end
        end
    end
    return best
end

-- 同一只怪物到受击队友的最近/最远距离（队友受击距离范围）
function Main:partyVictimDistanceRange(mon, victims)
    local minD, maxD = nil, nil
    for _, v in ipairs(victims or {}) do
        local vx, vz = tonumber(v.x), tonumber(v.z)
        if vx and vz then
            local dx = (tonumber(mon.x) or 0) - vx
            local dz = (tonumber(mon.z) or 0) - vz
            local d = math.sqrt(dx * dx + dz * dz)
            if not minD or d < minD then minD = d end
            if not maxD or d > maxD then maxD = d end
        end
    end
    return minD, maxD
end

-- 多队友直接伤害只归给一只离受击队友最近的怪物；距离按该怪到最近/最远受击队友分别归池
function Main:selectPartyTargetMonster(monsters, victims)
    local best, bestD
    for _, mon in ipairs(monsters or {}) do
        if not mon.dead then
            local d = nil
            if victims and #victims > 0 then
                d = self:partyVictimDistance(mon, victims)
            end
            if d == nil then d = tonumber(mon.distance) or 0 end
            if not best or d < (bestD or math.huge) then
                best, bestD = mon, d
            end
        end
    end
    return best
end

function Main:applyPartyDamageTarget(mon, partyDmg, victims)
    if not mon or not partyDmg or partyDmg <= 0 then return end
    local minD, maxD = self:partyVictimDistanceRange(mon, victims)
    if minD == nil then
        minD = tonumber(mon.distance) or 0
        maxD = minD
    end
    mon.party_p_loss = partyDmg
    mon.party_distance = minD
    local d = mon.party_distances
    if not d then
        d = {}
        mon.party_distances = d
    end
    d[1] = minD
    if maxD and maxD > minD + 0.001 then
        d[2] = maxD
    else
        d[2] = nil
    end
end

-- 结算某只怪的观察滚动段；多人直接伤害分别按最近/最远受击队友距离写入对应池
function Main:recordObservedState(mon, s)
    if type(s) ~= "table" then return false end
    local ms = self.micro and self.micro.states and self.micro.states[mon.ptr]
    if ms and ms.b == s.cur then return false end
    -- 学习/观察模式下按上一段 A（s.prev）累计权重（多距离也只记一次）：
    -- 段内有玩家伤害记一次伤害动作权重；无伤害且 A 持续够长记一次待机权重。
    local segA, segB = s.prev, s.cur
    -- 飞行判定只算一次，供 A 权重累计与各距离段记录复用
    local flying = self:isFlyingMonster(mon)
    local pool = self.micro_pool
    if flying and self.flying_pool then
        if s.ctx and s.ctx.distance == "4000_plus" then
            pool = nil
        else
            pool = self.flying_pool
        end
    end
    local damageError = false
    if segA and segB and segA ~= segB then
        -- 方向权重：只按被命中玩家方向写入 A（前/后各一次；未命中不加）
        if self.micro and (s.hit_dir_front or s.hit_dir_back) then
            if s.hit_dir_front then self.micro:addDirWeight(pool, mon, segA, "front") end
            if s.hit_dir_back then self.micro:addDirWeight(pool, mon, segA, "back") end
        end
        if (s.p or 0) > 0 then
            -- 同一 A→B 连续命中伤害波动过大视为数据错误：
            -- 该招式重新视为过渡动作，本次脏样本不写入学习/观察池
            if pool and pool.noteHitDamage then
                damageError = pool:noteHitDamage(mon.mon_id, segA, segB, s.p) == true
            end
            if not damageError and pool and pool.addADamage then
                pool:addADamage(mon.mon_id, segA)
            end
        elseif s.prev_duration and s.prev_duration >= (self.config.micro_min_action_time or 0.2) then
            if pool and pool.addAIdle then pool:addAIdle(mon.mon_id, segA) end
        end
    end
    if damageError or (s.p or 0) <= 0 then
        return false
    end
    local wrote = false
    local segPool = (flying and self.flying_pool) or self.micro_pool
    if s.party_distances and #s.party_distances > 0 then
        for _, d in ipairs(s.party_distances) do
            local ctx = {
                direction = s.ctx and s.ctx.direction,
                distance = self.micro:distanceOf(d),
            }
            if self:recordObservedSegment(mon, s.prev, s.cur, s.p or 0, s.m or 0, ctx, flying, segPool) then
                wrote = true
            end
        end
    else
        wrote = self:recordObservedSegment(mon, s.prev, s.cur, s.p or 0, s.m or 0, s.ctx, flying, segPool)
    end
    return wrote
end

local function addObserveDamage(self, mon, dst, player)
    local p = tonumber(mon.party_p_loss or mon.p_loss) or 0
    local m = tonumber(mon.m_loss) or 0
    -- 命中玩家方向：只记录被命中玩家方向（前/后；同一段前后都命中则都记，段结束写入方向权重）；
    -- 前/后方向都已记录时不再重复读取四元数
    if p > 0 and not (dst.hit_dir_front and dst.hit_dir_back) then
        local df, db = self.adapter:hitDirsOf(mon, player)
        if df then dst.hit_dir_front = true end
        if db then dst.hit_dir_back = true end
    end
    -- 有伤害时按受击队友距离更新本段距离，避免用本地玩家距离污染距离池
    if p > 0 and dst.ctx then
        if mon.party_distances and #mon.party_distances > 0 then
            dst.party_distances = mon.party_distances
            dst.ctx.distance = self.micro:distanceOf(mon.party_distances[1])
        else
            dst.ctx.distance = self.micro:distanceOf(mon.party_distance or mon.distance)
        end
    end
    SkillUtil.addDamage(dst, p, m, self.config.micro_hit_threshold or 0.02)
end

function Main:observeCombos(mon, player, now)
    if not self.config.micro_observe_combos then return end
    if not (self.micro and (self.micro.enabled or self.learning
        or (self.mode == "fixed" and self.learning_in_fixed))) then return end
    if type(mon) ~= "table" or type(mon.fsm) ~= "number" then return end
    local observeDist = mon.party_distance or mon.distance
    if not self:inLearningRange(mon, observeDist) then
        self.observe_states[mon.ptr] = nil
        return
    end
    if mon.dead or mon.fsm_valid == false then
        self.observe_states[mon.ptr] = nil
        return
    end
    if SkillUtil.isForbidden(self.config, mon.fsm) then
        self.observe_states[mon.ptr] = nil
        return
    end

    -- 单招自己写入的 B 不重复统计
    local ms = self.micro.states[mon.ptr]
    if ms and ms.busy then
        self.observe_states[mon.ptr] = nil
        return
    end

    local s = self.observe_states[mon.ptr]
    if not s or s.mon_id ~= mon.mon_id then
        local ctx = self.micro:contextOf(mon, player, now)
        if ctx then ctx.distance = self.micro:distanceOf(mon.party_distance or mon.distance) end
        s = {
            mon_id = mon.mon_id,
            prev = nil,
            cur = mon.fsm,
            cur_since = now,
            prev_duration = nil,
            p = 0,
            m = 0,
            hit = false,
            ctx = ctx,
        }
        self.observe_states[mon.ptr] = s
        return
    end

    -- 异常/中毒 DoT 首次招式识别（学习观察路径）：只认“无持续掉血→有”的首次 A→B 段；
    -- 无 DoT 时也通知，用于在保持时间后复位持续掉血状态
    local dot = tonumber(player and player.dot_p_loss) or 0
    if dot >= (self.config.micro_burn_threshold or 0.005) then
        -- 异常技能判定：持续伤害期间每帧通知 trackBurn（累计持续时长，≥5s 才贴标签）
        self.micro:trackBurn(mon, player, { last_fsm = s.prev or s.cur }, now)
    elseif self.micro.burn_states and self.micro.burn_states[mon.ptr] then
        -- 无 DoT 时只在存在异常状态记录时通知，用于冷却/复位
        self.micro:trackBurn(mon, player, nil, now)
    end

    if mon.fsm == s.cur then
        addObserveDamage(self, mon, s, player)
        return
    end

    -- 动作切换：结算上一段 A->B
    addObserveDamage(self, mon, s, player)
    local a, b = s.prev, s.cur
    local written = ms and ms.b == b
    local ended_duration = now - (s.cur_since or now)
    if not written then
        self:recordObservedState(mon, s)
    end

    s.prev = s.cur
    s.cur = mon.fsm
    s.cur_since = now
    s.prev_duration = ended_duration
    s.p, s.m, s.hit = 0, 0, false
    s.hit_dir_front = nil
    s.hit_dir_back = nil
    s.party_distances = nil
    s.ctx = self.micro:contextOf(mon, player, now)
    if s.ctx then s.ctx.distance = self.micro:distanceOf(mon.party_distance or mon.distance) end
end

-- -----------------------------------------------------------------------------
-- 多人：单招路径的队伍受击
-- -----------------------------------------------------------------------------

-- 飞行状态判定：dy < ground_dy 必为地面；dy >= air_dy 必为飞行；100~201 灰区查询飞行白名单
-- 地形高度差门（玩家与怪物 y 差，按怪滞回）：关闭时该怪不学习不代理（含非飞行招式）
function Main:flyingAltGateOpen(mon)
    local trace = self.flying_trace
    if trace and trace.altGateOpen then
        return trace:altGateOpen(mon)
    end
    return true
end

function Main:isFlyingMonster(mon)
    if type(mon) ~= "table" then return false end
    -- 高度差门关闭：不判定飞行（不学习不代理）
    if not self:flyingAltGateOpen(mon) then return false end
    local cfg = self.config
    local airDy = cfg.flying_whitelist_air_dy or 201
    local groundDy = cfg.flying_whitelist_ground_dy or 100
    local trace = self.flying_trace
    -- 观察距离门关闭期间不做飞行判定（需回到 <2000 才恢复）
    if trace and trace.isGateOpen and not trace:isGateOpen(mon) then
        return false
    end
    local dy = nil
    if trace and trace.states then
        local st = trace.states[mon.ptr]
        if st and st.ground_y then
            dy = (tonumber(mon.y) or 0) - st.ground_y
        end
    end
    if dy ~= nil then
        if dy < groundDy then return false end
        if dy >= airDy then return true end
    end
    if self.flying_whitelist then
        return self.flying_whitelist:isWhitelisted(mon.mon_id, mon.fsm)
    end
    return false
end

-- 飞行高度状态追踪：每帧取 fsm/坐标/高度差（仅内存，不写日志/不更新 HP 基准）
function Main:traceFlying(now)
    local trace = self.flying_trace
    if not trace or not self.adapter or not self.adapter.traceFrame then return end
    local snaps = self.last_monsters
    if not snaps or #snaps == 0 then
        return
    end
    local frame = self.adapter:traceFrame(snaps)
    if not frame then return end
    local player = frame.player
    for _, mon in ipairs(frame.monsters or {}) do
        trace:update(mon, player, now, self.frame)
    end
end

-- 是否处于单招学习活跃期（独立单招启用且未暂停，或有待结算的 B 窗口）
function Main:isMicroPartyActive()
    if self.mode ~= "fixed" or not self.micro then return false end
    local busy = self.micro:hasBusy()
    if self.micro.paused and not busy then return false end
    return self.micro.enabled or busy
end

function Main:resetPartyLoss()
    self.party_tick_frame = nil
    self.party_ok = false
    self.party_micro_acc = 0
    self.party_sample_acc = 0
    self.party_micro_direct_acc = 0
    self.party_sample_direct_acc = 0
end

-- 每帧读取一次全队受击增量，分别累加给单招与采样两个消费者
function Main:partyTick()
    if self.party_tick_frame == self.frame then return end
    self.party_tick_frame = self.frame
    -- 提前刷新帧快照：partyLoss 可直接复用同帧本地玩家快照的 hp/fsm/lmt，避免重复 C 读取
    local snaps = self.last_monsters
    if snaps and #snaps > 0 and self.adapter.prepareFrame then
        self.adapter:prepareFrame(snaps)
    end
    local delta = self.adapter.partyLoss and self.adapter:partyLoss() or nil
    local directDelta = (delta ~= nil) and (self.adapter.party_direct_loss or 0) or 0
    if delta == nil then
        self.party_ok = false
        self.party_micro_acc = 0
        self.party_sample_acc = 0
        self.party_micro_direct_acc = 0
        self.party_sample_direct_acc = 0
        return
    end
    self.party_ok = true
    self.party_micro_acc = (self.party_micro_acc or 0) + delta
    self.party_sample_acc = (self.party_sample_acc or 0) + delta
    self.party_micro_direct_acc = (self.party_micro_direct_acc or 0) + directDelta
    self.party_sample_direct_acc = (self.party_sample_direct_acc or 0) + directDelta
end

-- 单招消费者：取自上次单招读取以来的全队掉血（读不到队伍返回 nil）
-- 多人队伍掉血消费（单招/采样共用）：tick 帧内取累计值并清零；否则直接读队伍
function Main:partyLossTake(accField, directField, resetAll)
    if self.party_tick_frame == self.frame then
        if not self.party_ok then return nil, 0 end
        local v = self[accField] or 0
        local dv = self[directField] or 0
        self[accField] = 0
        self[directField] = 0
        return v, dv
    end
    if resetAll then
        self.party_micro_acc = 0
        self.party_sample_acc = 0
        self.party_micro_direct_acc = 0
        self.party_sample_direct_acc = 0
    end
    if self.adapter.partyLoss then
        local v = self.adapter:partyLoss()
        local dv = (v ~= nil) and (self.adapter.party_direct_loss or 0) or 0
        return v, dv
    end
    return nil, 0
end

-- 单招消费者：取自上次单招读取以来的全队掉血（读不到队伍返回 nil）
function Main:partyLossForMicro()
    return self:partyLossTake("party_micro_acc", "party_micro_direct_acc", false)
end

-- 采样消费者：取自上次采样以来的全队掉血（读不到队伍返回 nil）
function Main:partyLossForSample()
    return self:partyLossTake("party_sample_acc", "party_sample_direct_acc", true)
end

function Main:sample(now)
    local frame = self.adapter:collect()
    local player = frame.player

    -- 换图：仅营地 4 图热重载配置并清空内存重置（强制关闭学习）；
    -- 非营地换图保留内存数据、不热重载；一键自动化开启时自动开启学习，
    -- 延迟 map_auto_delete_delay 秒后自动 Del 进入代理。
    if frame.map_id and frame.map_id > 0 then
        if self.last_map and self.last_map > 0 and self.last_map ~= frame.map_id then
            local isTown = self.config.town_maps and self.config.town_maps[frame.map_id] == true
            if isTown then
                self:reloadConfig()
                self.miner:flushAll(now)
                self:saveAll("地图切换")
                self:resetForMapSwitch()
                self.pendingInsertAt = nil
                self.pendingDeleteAt = nil
                self.log:info("map",
                    "地图切换 %d → %d，营地地图：已热重载配置、清空内存重置状态并强制关闭学习",
                    self.last_map, frame.map_id)
            elseif self.auto_proxy_learning then
                self:autoStartLearning(now)
                self.pendingDeleteAt = now + (self.config.map_auto_delete_delay or 2.0)
                self.pendingInsertAt = nil
                self.log:info("map",
                    "地图切换 %d → %d，非营地：保留内存，自动开启学习，%.1f 秒后若有怪物学习数据则自动执行 Del 进入代理模式",
                    self.last_map, frame.map_id, self.config.map_auto_delete_delay or 2.0)
            else
                self.pendingInsertAt = nil
                self.pendingDeleteAt = nil
                self.log:info("map",
                    "地图切换 %d → %d，非营地：保留内存（一键自动化已关闭，不自动开启学习/代理）",
                    self.last_map, frame.map_id)
            end
        end
        self.last_map = frame.map_id
    end

    -- 据点/村里地图（配置 town_maps）：强制关闭学习状态，不设延迟自动翻转
    if frame.map_id and frame.map_id > 0
        and self.config.town_maps and self.config.town_maps[frame.map_id] then
        if self.learning or self.learning_in_fixed then
            self.learning = false
            self.learning_in_fixed = false
            self.config.micro_observe_combos = false
            self.observe_states = {}
            self.log:info("map", "据点地图 %d：强制关闭学习", frame.map_id)
        end
        self.pendingInsertAt = nil
        self.pendingDeleteAt = nil
    end

    self.alive = {}
    self.last_monsters = frame.monsters
    self:logRawMonsterIds(self.last_monsters)

    -- 多人：只归给一只离受击队友最近的怪；距离按“怪物→最近/最远受击队友”分别记录对应池；
    -- 只使用直接伤害（排除中毒/异常等 DoT）
    local partyLoss, partyDirect = self:partyLossForSample()
    local partyDmg = tonumber(partyDirect) or 0
    if partyLoss ~= nil then
        local dot = (tonumber(partyLoss) or 0) - (tonumber(partyDirect) or 0)
        player.dot_p_loss = dot > 0 and dot or 0
    end
    if partyLoss ~= nil then
        -- 队伍口径代理本地/队友伤害，避免 adapter 本地 p_loss 再重复计入
        for _, mon in ipairs(frame.monsters) do mon.p_loss = nil end
        if partyDmg > 0 then
            local victims = self.adapter.party_victims
            local directVictims = {}
            for _, v in ipairs(victims or {}) do
                if (tonumber(v.direct) or 0) > 0 then
                    directVictims[#directVictims + 1] = v
                end
            end
            if #directVictims > 0 then victims = directVictims end
            local target = self:selectPartyTargetMonster(frame.monsters, victims)
            self:applyPartyDamageTarget(target, partyDmg, victims)
        end
    end

    local outOfRangePtrs = {}
    local needSaveOutOfRange = false

    for _, mon in ipairs(frame.monsters) do
        self.alive[mon.ptr] = true
        local altOpen = self:flyingAltGateOpen(mon)
        if not altOpen then
            -- 高低差门关闭：该怪不学习（含非飞行招式），丢弃未结算观察段
            if self.observe_states[mon.ptr] then self.observe_states[mon.ptr] = nil end
            if self.miner and self.miner.discard then self.miner:discard(mon.ptr) end
        end
        local observeDist = mon.party_distance or mon.distance
        local inObserveRange = self:inLearningRange(mon, observeDist)
        if altOpen and not inObserveRange then
            -- 超出普通观察范围（7000）：先把当前未结算段结算进内存记录，
            -- 随后 saveAll 写盘，再清除临时观察状态（写盘优先于清除）
            local pending = false
            local s = self.observe_states[mon.ptr]
            if s then
                pending = true
                if self:recordObservedState(mon, s) then
                    needSaveOutOfRange = true
                end
            end
            if self.miner and self.miner.hasSession and self.miner:hasSession(mon.ptr) then
                pending = true
                if self.miner:flush(mon.ptr, now) then
                    needSaveOutOfRange = true
                end
            end
            if pending then
                outOfRangePtrs[#outOfRangePtrs + 1] = mon.ptr
            end
        end
        if self.mode == "learning" then
            if self.learning and inObserveRange and altOpen then
                self.miner:observe(mon, now)
                self:observeCombos(mon, player, now)
            end
        elseif self.mode == "fixed" then
            if not (self.micro and self.micro.enabled) then
                -- 连招路径（回滚用）：预热策略、刷新快照
                self:getPolicy(mon.mon_id)
                if self.learning_in_fixed and inObserveRange and altOpen then
                    local st = self.executor.states[mon.ptr]
                    local serial = st and (st.repeat_serial or 0) or 0
                    local seen = self.repeat_seen[mon.ptr] or 0
                    if serial > seen then
                        self.repeat_seen[mon.ptr] = serial
                        -- 复读的那一招作为新一段的起点，让后续学习能看到重复动作
                        self.miner:flush(mon.ptr, now)
                    elseif serial < seen then
                        self.repeat_seen[mon.ptr] = serial
                    end
                    mon.forced = st and true or false
                    self.miner:observe(mon, now)
                    -- 连招模式边代理边学习时，同时观察学习单招 A->B
                    self:observeCombos(mon, player, now)
                end
            elseif self.micro and self.micro.enabled then
                if inObserveRange and altOpen and self.config.micro_observe_combos and not self.micro.paused then
                    -- 单招学习模式下同时学习连招与单招 A->B
                    if self.miner then self.miner:observe(mon, now) end
                    self:observeCombos(mon, player, now)
                end
            end
        end
    end

    -- 越界保留：先写盘（沿用 saveAll，仅写脏数据），再清除未结算临时段
    if needSaveOutOfRange then
        self:saveAll("观察越界保留")
    end
    for _, ptr in ipairs(outOfRangePtrs) do
        self.observe_states[ptr] = nil
        if self.miner and self.miner.discard then self.miner:discard(ptr) end
    end

    if self.mode == "fixed" then self:fixedStatus(now) end
end

-- 每帧单招学习：只读当前动作/血量，A 接近尾声时查安全池并单步替换
-- 读取本帧怪物视图到复用数组 dst（截断尾部），同时选出最近的非死亡怪作为 target
function Main:readFrameMonsters(snaps, needProgress, dst)
    local n, target = 0, nil
    for _, snap in ipairs(snaps) do
        local mon = self.adapter:readMonsterFrame(snap.ptr, snap, needProgress)
        if mon and mon.mon_id ~= "" then
            n = n + 1
            dst[n] = mon
            if not mon.dead and (not target or mon.distance < target.distance) then
                target = mon
            end
        end
    end
    for i = n + 1, #dst do dst[i] = nil end
    return n, target or dst[1]
end

function Main:microFrame(now, allowNew)
    if self.mode ~= "fixed" or not self.micro then return end
    local snaps = self.last_monsters
    if not snaps or #snaps == 0 then
        self:logNoMonsters(now)
        return
    end
    -- 暂停且没有待结算的 B：直接交还原生 AI，不读帧
    if self.micro.paused and not self.micro:hasBusy() then return end

    if self.adapter.prepareFrame then self.adapter:prepareFrame(snaps) end
    local player = self.adapter:readPlayerFrame()
    -- 单招学习统计全队受击；读不到队伍或关闭 party_hp_enabled 时保留本地玩家 p_loss
    -- 多人直接伤害通过 mon.party_p_loss 分发给最近/最远怪，player.p_loss 置0避免重复/DoT计入
    local partyLoss, partyDirect = self:partyLossForMicro()
    local partyMode = partyLoss ~= nil
    if partyMode then
        player.p_loss = 0
        local dot = (partyLoss or 0) - (partyDirect or 0)
        player.dot_p_loss = dot > 0 and dot or 0
    else
        -- 非队伍/读不到队伍：本地路径同样只使用直接受击伤害（排除中毒/异常 DoT）
        player.p_loss = player.direct_p_loss or 0
    end
    local monsters = self._micro_monsters
    local n, target = self:readFrameMonsters(snaps, allowNew, monsters)
    if n == 0 then return end

    -- 多人：伤害归给当前目标怪；距离按该怪到最近/最远受击队友分别记录对应池；只计直接伤害（排除 DoT）
    local partyDmg = partyDirect or 0
    if partyMode and partyDmg > 0 then
        local victims = self.adapter.party_victims
        -- 复用临时数组，避免每次队伍掉血都分配新表
        local directVictims = self._direct_victims
        if not directVictims then
            directVictims = {}
            self._direct_victims = directVictims
        end
        local dc = 0
        for _, v in ipairs(victims or {}) do
            if (v.direct or 0) > 0 then
                dc = dc + 1
                directVictims[dc] = v
            end
        end
        for i = dc + 1, #directVictims do directVictims[i] = nil end
        if dc > 0 then victims = directVictims end
        self._pendingPartyDmg = partyDmg
        self._pendingPartyVictims = victims
    end

    if partyMode and partyDmg > 0 then
        self:applyPartyDamageTarget(target, partyDmg, self._pendingPartyVictims)
    end
    self._pendingPartyDmg = nil
    self._pendingPartyVictims = nil

    for _, mon in ipairs(monsters) do
        mon.is_target = (mon == target)
        self.micro:update(mon, player, now, allowNew)
    end
end

-- 每帧执行器：只读 fsm/血量，不做完整学习采样，保证动作切换窗口不被 4Hz 采样错过
function Main:executorFrame(now)
    if self.mode ~= "fixed" then return end
    local snaps = self.last_monsters
    if not snaps or #snaps == 0 then
        self:logNoMonsters(now)
        return
    end

    if self.adapter.prepareFrame then self.adapter:prepareFrame(snaps) end
    local player = self.adapter:readPlayerFrame()
    local monsters = self._exec_monsters
    local n, target = self:readFrameMonsters(snaps, false, monsters)
    if n == 0 then return end

    -- 玩家掉血只归因给最近的非死亡怪
    if target then
        target.is_target = true
        target.p_loss = player.p_loss
        target.player_dead = player.dead
    end

    for _, mon in ipairs(monsters) do
        if not self:flyingAltGateOpen(mon) then
            -- 高低差门关闭：不代理（含非飞行招式），中止进行中的窗口
            self.executor:abort(mon.ptr, "altitude_gate", now)
        else
            local ok, reason = self.adapter:canIntervene(mon, player)
            if not ok then
                -- 血量偶发读不到时保持现状，等下一帧，不打断正在进行的代理
                local transient = (reason == "monster_dead" and mon.hp_valid == false)
                    or (reason == "player_unreadable" and player.hp_valid == false)
                if not transient then
                    self:logGuard(mon, reason, now)
                    self.executor:abort(mon.ptr, reason, now)
                end
            else
                local policy = self:getPolicy(mon.mon_id)
                if not policy or #policy.combos == 0 then
                    self:logNoPolicy(mon, now)
                else
                    self.executor:update(mon, player, policy, now)
                end
            end
        end
    end
end

-- 固化模式下「为什么没代理」的诊断（同一原因 8 秒最多一条）
function Main:logGuard(mon, reason, now)
    if self.config.print_enabled == false then return end
    if self.config.fixed_verbose == false then return end
    -- 距离过远不打印诊断日志（避免在远处刷屏）
    if reason == "too_far" then return end
    if not mon or not mon.ptr then return end

    -- 用两级表缓存（ptr -> reason -> 时间），避免每帧拼接字符串
    local byMon = self.guard_log[mon.ptr]
    if type(byMon) ~= "table" then
        byMon = {}
        self.guard_log[mon.ptr] = byMon
    end
    if now - (byMon[reason] or 0) < 8 then return end
    byMon[reason] = now

    local text = LogText.reasonName(reason)

    self.log:info("guard_" .. tostring(reason),
        "[%s] 暂未代理：%s（招式状态=%s 距离=%d 地图=%d）",
        tostring(mon.mon_id), text, tostring(mon.fsm),
        math.floor(mon.distance or 0), self.adapter.map_id or 0)
end

function Main:logNoPolicy(mon, now)
    if self.config.print_enabled == false then return end
    if self.config.fixed_verbose == false then return end
    local byMon = self.guard_log[mon.ptr]
    if type(byMon) ~= "table" then
        byMon = {}
        self.guard_log[mon.ptr] = byMon
    end
    if now - (byMon.nopolicy or 0) < 30 then return end
    byMon.nopolicy = now
    self.log:info("nopolicy", "[%s] 策略为空，暂无连招可代理", tostring(mon.mon_id))
end

-- 视野内无怪物时的限频诊断（8 秒最多一条；同时输出接口原始/解析失败计数）
function Main:logNoMonsters(now)
    if self.config.print_enabled == false then return end
    local byKey = self.guard_log[0]
    if type(byKey) ~= "table" then
        byKey = {}
        self.guard_log[0] = byKey
    end
    if now - (byKey.nomonster or 0) < 8 then return end
    byKey.nomonster = now
    local cs = self.adapter.last_collect_stats
    local raw = cs and cs.raw or 0
    local failed = cs and cs.failed or 0
    self.log:info("guard_no_monster",
        "[代理] 暂未代理：视野内没有怪物（接口原始=%d 解析失败=%d）",
        raw, failed)
    if raw == 0 and type(MHW_AILearn_GetMonsterHookStats) == "function" then
        local st = MHW_AILearn_GetMonsterHookStats()
        if type(st) == "table" then
            self.log:info("guard_no_monster_hooks",
                "[代理] 怪物钩子统计：表内=%d 构造=%d 构造新增=%d 动作捕获=%d 销毁=%d",
                tonumber(st.size) or 0, tonumber(st.ctor) or 0,
                tonumber(st.ctor_added) or 0, tonumber(st.launch_added) or 0,
                tonumber(st.dtor) or 0)
            self.log:info("guard_no_monster_hookstate",
                "[代理] 怪物钩子安装状态：构造=%d 析构=%d 动作=%d",
                st.hook_ctor and 1 or 0, st.hook_dtor and 1 or 0, st.hook_launch and 1 or 0)
        end
    end
end

-- 当前被观察中的怪物：优先取 sample 标记的目标怪（is_target），否则回退为最近的一只
function Main:observedMonsters()
    local snaps = self.last_monsters or {}
    local out = {}
    for _, mon in ipairs(snaps) do
        if mon.is_target == true then
            out[#out + 1] = mon
        end
    end
    if #out == 0 and #snaps > 0 then
        local best, bestDist
        for _, mon in ipairs(snaps) do
            if not mon.dead then
                local d = tonumber(mon.distance) or math.huge
                if not best or d < bestDist then
                    best, bestDist = mon, d
                end
            end
        end
        if best then out[1] = best end
    end
    return out
end

-- 固化模式心跳：定期说明当前在等什么 / 代理到第几步（只打印被观察中的怪物）
function Main:fixedStatus(now)
    if self.config.print_enabled == false then return end
    local interval = self.config.fixed_status_interval or 0
    if interval <= 0 then return end
    if now - (self.last_status or 0) < interval then return end
    self.last_status = now

    local zh, en = {}, {}
    local state_key = self:modeStateKey()
    zh[#zh + 1] = string.format("[MHW-AILearn] ===== %s 状态 %s =====",
        LogText.modeName(state_key, false), os.date("%H:%M:%S"))
    en[#en + 1] = string.format("[MHW-AILearn] ===== %s status %s =====",
        LogText.modeName(state_key, true), os.date("%H:%M:%S"))
    local p = self.adapter.frame_player or self.adapter.player
    zh[#zh + 1] = string.format(
        "  玩家: 生命值=%.0f/%.0f 可读=%s 地图=%d | 基址=%.0f 玩家基址=%.0f 玩家指针=%.0f 血量指针=%.0f",
        p.hp or 0, p.hp_max or 0, tostring(p.hp_valid == true),
        self.adapter.map_id or 0, self.adapter.aob_player or 0,
        self.adapter.player_base or 0, self.adapter.player_ptr or 0,
        self.adapter.hp_ptr or 0)
    en[#en + 1] = string.format(
        "  Player: HP=%.0f/%.0f readable=%s map=%d | base=%.0f player base=%.0f player ptr=%.0f HP ptr=%.0f",
        p.hp or 0, p.hp_max or 0, tostring(p.hp_valid == true),
        self.adapter.map_id or 0, self.adapter.aob_player or 0,
        self.adapter.player_base or 0, self.adapter.player_ptr or 0,
        self.adapter.hp_ptr or 0)

    if self.micro and self.micro.enabled then
        zh[#zh + 1] = "  " .. self.micro:summary(false)
        en[#en + 1] = "  " .. self.micro:summary(true)
        local count = 0
        for _, snap in ipairs(self:observedMonsters()) do
            count = count + 1
            local mon = self.adapter:readMonsterFrame(snap.ptr, snap) or snap
            local st = self.micro.states[snap.ptr]
            local cd = self.micro.cooldowns[snap.ptr]
            local stateZh, stateEn
            if self.micro.paused then
                stateZh = "已暂停（原生 AI）"
                stateEn = "Paused (native AI)"
            elseif st and st.busy then
                stateZh = string.format("派生中 当前招=%d → 接续招=%d", st.a or 0, st.expected or 0)
                stateEn = string.format("Deriving current=%d -> next=%d", st.a or 0, st.expected or 0)
            elseif cd and cd > now then
                stateZh = string.format("冷却 %.1fs", cd - now)
                stateEn = string.format("Cooldown %.1fs", cd - now)
            else
                stateZh = "等待前摇"
                stateEn = "Waiting for startup"
            end
            local ps = self.micro_pool:stats(snap.mon_id)
            local phase = self.micro:phaseOf(mon)
            local ctx = self.micro:contextOf(mon, p, now)
            zh[#zh + 1] = string.format(
                "  %s | 阶段=%s 方向=%s 距离=%d(%s) | 招式状态=%d 进度=%.2f | 池=%d键/%d候选/%.0f样本 | %s",
                MonsterNames.display(snap.mon_id, false), LogText.phaseName(phase, false),
                LogText.directionName(ctx and ctx.direction, false),
                math.floor(mon.distance or 0), ctx and ctx.distance or "?",
                mon.fsm or 0, tonumber(mon.progress) or 0,
                ps.keys, ps.candidates, ps.samples, stateZh)
            en[#en + 1] = string.format(
                "  %s | phase=%s direction=%s distance=%d(%s) | move state=%d progress=%.2f | pool=%d keys/%d candidates/%.0f samples | %s",
                MonsterNames.display(snap.mon_id, true), LogText.phaseName(phase, true),
                LogText.directionName(ctx and ctx.direction, true),
                math.floor(mon.distance or 0), ctx and ctx.distance or "?",
                mon.fsm or 0, tonumber(mon.progress) or 0,
                ps.keys, ps.candidates, ps.samples, stateEn)
        end
        if count == 0 then
            local cs = self.adapter.last_collect_stats
            zh[#zh + 1] = string.format("  （视野内没有怪物：接口原始=%d 解析失败=%d）",
                cs and cs.raw or 0, cs and cs.failed or 0)
            en[#en + 1] = string.format("  (no monsters in view: raw=%d failed=%d)",
                cs and cs.raw or 0, cs and cs.failed or 0)
        end
        Core.logBilingual(2, table.concat(zh, "\n"), table.concat(en, "\n"))
        return
    end

    local count = 0

    for _, mon in ipairs(self:observedMonsters()) do
        count = count + 1
        -- 只对已有数据/文件的怪物构建策略，避免为路过怪物生成空存档
        local mon_data = self.data[mon.mon_id]
        if not mon_data and self.store:exists(mon.mon_id) then
            mon_data = self:getData(mon.mon_id)
        end
        local policy = mon_data and self:getPolicy(mon.mon_id) or nil
        local st = self.executor.states[mon.ptr]
        local cd = self.executor.cooldowns[mon.ptr]
        local stateZh, stateEn

        if st then
            if st.phase == "rest" then
                local rest = math.max(0, (st.until_time or now) - now)
                stateZh = string.format("休息 %.1fs", rest)
                stateEn = string.format("Resting %.1fs", rest)
            elseif st.phase == "safe" then
                stateZh = "安全池过渡"
                stateEn = "Safe-pool transition"
            else
                stateZh = string.format("代理中 组%d 第%d步", st.group or 0, st.step or 0)
                stateEn = string.format("Controlling group %d step %d", st.group or 0, st.step or 0)
            end
        elseif cd and cd > now then
            stateZh = string.format("冷却 %.1fs", cd - now)
            stateEn = string.format("Cooldown %.1fs", cd - now)
        elseif self.executor:budgetExceeded(mon.ptr, now) then
            stateZh = "本分钟代理次数用尽"
            stateEn = "Control budget exhausted for this minute"
        else
            stateZh = "等待起手"
            stateEn = "Waiting for starter"
        end

        local starter = policy and policy.starter_map and policy.starter_map[mon.fsm] ~= nil
        zh[#zh + 1] = string.format(
            "  %s | 招式状态=%d 距离=%d | 连招=%d | %s%s",
            MonsterNames.display(mon.mon_id, false), mon.fsm, math.floor(mon.distance or 0),
            policy and #policy.combos or 0,
            stateZh,
            starter and "  [当前招可起手]" or ""
        )
        en[#en + 1] = string.format(
            "  %s | move state=%d distance=%d | combos=%d | %s%s",
            MonsterNames.display(mon.mon_id, true), mon.fsm, math.floor(mon.distance or 0),
            policy and #policy.combos or 0,
            stateEn,
            starter and "  [current move can start]" or ""
        )
    end

    if count == 0 then
        local cs = self.adapter.last_collect_stats
        local raw = cs and cs.raw or 0
        local failed = cs and cs.failed or 0
        zh[#zh + 1] = string.format("  （视野内没有怪物：接口原始=%d 解析失败=%d）", raw, failed)
        en[#en + 1] = string.format("  (no monsters in view: raw=%d failed=%d)", raw, failed)
    end
    zh[#zh + 1] = "  " .. self.executor:summary(false)
    en[#en + 1] = "  " .. self.executor:summary(true)
    Core.logBilingual(2, table.concat(zh, "\n"), table.concat(en, "\n"))
end

function Main:stale(now)
    self.miner:stale(now, 12)

    if now - (self.last_cleanup or 0) < 5 then return end
    self.last_cleanup = now

    -- 清理已经离开视野的怪物
    local stale = {}
    for ptr in pairs(self.miner.sessions) do
        if not self.alive[ptr] then stale[#stale + 1] = ptr end
    end
    for _, ptr in ipairs(stale) do
        self.miner:flush(ptr, now) -- 先结算再遗忘，避免丢正在累积的连招
        self.miner:forget(ptr)
    end

    for ptr in pairs(self.executor.states) do
        if not self.alive[ptr] then
            self.executor:abort(ptr, "monster_lost", now)
        end
    end

    if self.micro then
        for ptr in pairs(self.micro.states) do
            if not self.alive[ptr] then self.micro.states[ptr] = nil end
        end
        for ptr in pairs(self.micro.cooldowns) do
            if not self.alive[ptr] then self.micro.cooldowns[ptr] = nil end
        end
        for ptr in pairs(self.micro.chains) do
            if not self.alive[ptr] then self.micro.chains[ptr] = nil end
        end
    end
    for ptr in pairs(self.observe_states or {}) do
        if not self.alive[ptr] then self.observe_states[ptr] = nil end
    end
end

function Main:saveAll(reason)
    local saved, total = 0, 0
    local autoReason = reason == "自动保存" or reason == "观察越界保留"
    for mon_id, d in pairs(self.data) do
        total = total + 1
        if d.dirty then
            self:pruneCombos(d)
            self.learner:prune(mon_id, 400)
            d.arms = self.learner:export(mon_id)
            local ok = self.store:saveMonster(mon_id, d, reason)
            if ok then
                saved = saved + 1
                d.dirty = false
            else
                d.dirty = true -- 写盘失败：保留脏标记，下次保存重试
            end
        end
    end
    if saved > 0 then
        self.store:saveIndex()
        self.log:debug("save", "保存 %d/%d 只怪物（%s）", saved, total, LogText.reasonName(reason))
        if self.config.export_json and not autoReason then
            self.report:exportAll(self.data, (self.config.data_dir or "MHW-AILearn/data") .. "/lab.json")
        end
    end
    -- 单招安全池与连招数据共用同一个保存时机，不再每学完一个 B 单独写盘
    if self.micro_pool then
        self.micro_pool:saveAll(reason)
    end
    if self.flying_pool then
        self.flying_pool:saveAll(reason)
    end
    if self.flying_whitelist then
        self.flying_whitelist:flush(reason)
    end
    if self.transition_pool then
        self.transition_pool:flush(reason)
    end
    -- 保存学习数据后清除 Lua 垃圾，降低后续运行的内存占用
    collectgarbage("collect")
    return saved
end

-- -----------------------------------------------------------------------------
-- 热键
-- -----------------------------------------------------------------------------

-- 只在「按下」的那一帧返回 true，避免长按连续触发
function Main:edge(vk)
    local down
    if self.rawKeyCheck then
        down = self.rawKeyCheck(vk) == true
    else
        down = self.adapter:key(vk)
    end
    if not down then
        self.key_state[vk] = false
        return false
    end
    if self.key_state[vk] then return false end
    self.key_state[vk] = true
    return true
end

-- 批量热键上沿检测（按槽位编号保存上一次按键状态）
function Main:keyEdge(name, down)
    local ks = self._keyEdgeState
    if not ks then
        ks = {}
        self._keyEdgeState = ks
    end
    local was = ks[name] == true
    down = down == true
    ks[name] = down
    return down and not was
end

-- 当前学习/代理模式名称（单招或连招），用于热键日志
function Main:learningModeName()
    return (self.micro and self.micro.enabled) and "单招" or "连招"
end

-- Insert 键的完整效果（手动按 Insert 与地图切换后延迟自动切换共用）
function Main:handleInsert(now)
    if self.mode == "fixed" then
        if self.micro and self.micro.enabled then
            -- 第一次 Insert：先开启观察模式，不打断当前拦截
            if not self.config.micro_observe_combos and not self.micro.paused then
                self.config.micro_observe_combos = true
                self.log:info("hotkey", "学习已开启，当前模式：%s（连招+单招都学）", self:learningModeName())
                return
            end
            local paused = not self.micro.paused
            self.micro:setPaused(paused)
            -- 单招学习开启时同步开启观察模式
            self.config.micro_observe_combos = not paused
            self.log:info("hotkey", paused
                and "学习已暂停，当前模式：%s"
                or "学习已开启，当前模式：%s（连招+单招都学）", self:learningModeName())
            return
        end
        -- 连招路径：固化下不退出代理，只切换“边代理边学习”
        self.learning_in_fixed = not self.learning_in_fixed
        -- 与单招学习开关同步：开启学习时同时观察学单招，关闭时关闭观察
        self.config.micro_observe_combos = self.learning_in_fixed
        self.log:info("hotkey", self.learning_in_fixed
            and "学习已开启，当前模式：%s（连招+单招都学）"
            or "学习已暂停，当前模式：%s", self:learningModeName())
        return
    end
    if self.mode ~= "learning" then self:setMode("learning", now) end
    self.learning = not self.learning
    self.config.micro_observe_combos = self.learning
    self.log:info("hotkey", self.learning
        and "学习已开启，当前模式：%s（连招+单招都学）"
        or "学习已暂停，当前模式：%s", self:learningModeName())
end

-- 当前地图怪物是否已有学习数据（连招存档 / 单招池内存或存档）
function Main:hasLearnedDataForMonsters(monsters)
    for _, mon in ipairs(monsters or {}) do
        local id = mon and mon.mon_id
        if type(id) == "string" and id ~= "" then
            local d = self.data and self.data[id]
            if d and type(d.combos) == "table" and next(d.combos) ~= nil then
                return true
            end
            if (not d) and self.store and self.store.exists and self.store:exists(id) then
                return true
            end
            local pool = self.micro_pool
            if pool then
                local cached = pool.cache and pool.cache[id]
                if cached and type(cached.entries) == "table" and next(cached.entries) ~= nil then
                    return true
                end
                local f = io.open(pool:path(id), "r")
                if f then
                    f:close()
                    return true
                end
            end
        end
    end
    return false
end

-- 打印怪物原始 ID/sub 十六进制（同一 ptr+id+sub 只打印一次），用于名称表重新校准
function Main:logRawMonsterIds(monsters)
    local seen = self._raw_id_seen
    if not seen then
        seen = {}
        self._raw_id_seen = seen
    end
    local idCache = self.adapter and self.adapter.id_cache
    for _, mon in ipairs(monsters or {}) do
        local ptr = mon and mon.ptr
        local info = idCache and idCache[ptr]
        if type(ptr) == "number" and type(info) == "table" and type(info.id) == "number" then
            local sub = type(info.sub) == "number" and info.sub or 0
            local key = ptr .. ":" .. info.id .. ":" .. sub
            if not seen[key] then
                seen[key] = true
                self.log:info("monster_raw_id",
                    "[代理] 怪物原始值：ptr=0x%X id=0x%X(%d) sub=0x%X(%d) mon_id=%s",
                    ptr, info.id, info.id, sub, sub, mon.mon_id or "")
            end
        end
    end
end

-- 非营地换图自动学习：已在学习则保持；代理中则切回学习并开启（不热重载、不清空学习数据）
function Main:autoStartLearning(now)
    if self.mode ~= "learning" then
        self:setMode("learning", now)
    end
    if not self.learning then
        self:handleInsert(now)
    end
end

-- 换图统一重置：清空内存状态并把学习/代理切回初始态（调用方负责保存与 pending 设置）
function Main:resetForMapSwitch()
    self.miner:reset()
    self.observe_states = {}
    self.observe_gates = {}
    self.executor:reset()
    if self.micro then
        self.micro:reset()
        self.micro:setPaused(false)
    end
    self.adapter:reset()
    self:resetPartyLoss()
    if self.flying_trace then self.flying_trace:resetAll() end
    self.repeat_seen = {}
    self.alive = {}
    self.last_monsters = {}
    self.guard_log = {}
    self.policy_logged = {}
    self.micro_seed_cache = {}
    self.last_status = 0
    self.learning = false
    self.learning_in_fixed = false
    self.mode = "learning"
    self.config.mode = "learning"
    self.config.micro_observe_combos = false
    self.pendingDeleteAt = nil
    self.pendingInsertAt = nil
    collectgarbage("collect")
end

function Main:hotkeys(now)
    -- 每帧检测按下沿（避免 0.7 秒内短按被漏掉），但两次热键响应至少间隔 0.7 秒。
    if now - (self.last_key or 0) < 0.7 then return end
    -- 批量读取 5 个热键（一次 C++ 调用；无批量接口时回退逐个 edge）
    local eInsert, eDelete, eHome, eF5, eF12
    if self.rawKeyEdgeMask then
        -- C++ 批量按下沿（一次调用替代 5 次 Lua keyEdge 方法调用）
        eInsert, eDelete, eHome, eF5, eF12 = self.rawKeyEdgeMask(45, 46, 36, 116, 123)
    elseif self.rawKeyCheckMask then
        local ins, del, home, f5, f12 = self.rawKeyCheckMask(45, 46, 36, 116, 123)
        eInsert = self:keyEdge(1, ins)
        eDelete = self:keyEdge(2, del)
        eHome = self:keyEdge(3, home)
        eF5 = self:keyEdge(4, f5)
        eF12 = self:keyEdge(5, f12)
    else
        eInsert = self:edge(45)
        eDelete = self:edge(46)
        eHome = self:edge(36)
        eF5 = self:edge(116)
        eF12 = self:edge(123)
    end

    if eInsert then          -- Insert
        self.last_key = now
        self.pendingInsertAt = nil
        self.pendingDeleteAt = nil
        self:handleInsert(now)
        return
    end

    if eDelete then          -- Delete
        self.last_key = now
        self.pendingInsertAt = nil
        self.pendingDeleteAt = nil
        self:onDelete(now)
        return
    end

    if eHome then          -- Home
        self.last_key = now
        self.pendingInsertAt = nil
        self.pendingDeleteAt = nil
        if self.mode ~= "learning" then
            self.miner:reset()
            self:setMode("learning", now)
            self.learning = false
            self.config.micro_observe_combos = false
            self.log:info("hotkey", "退出代理并同时退出学习，恢复原生学习")
        end
        return
    end

    if eF5 then         -- F5：自动代理学习热开关
        self.last_key = now
        self.auto_proxy_learning = not self.auto_proxy_learning
        if self.auto_proxy_learning then
            self.log:info("hotkey", "一键自动化学习并代理：开")
        else
            self.pendingDeleteAt = nil
            self.pendingInsertAt = nil
            self.log:info("hotkey", "一键自动化学习并代理：关")
        end
        return
    end

    if eF12 then         -- F12：连招模式 / 独立单招模式 切换
        self.last_key = now
        if self.mode == "fixed" then
            self.log:info("hotkey",
                "当前模式状态：%s；迭代模式下请先按 Home 关闭代理，再进行切换模式",
                LogText.modeName(self:modeStateKey()))
            return
        end
        if not self.micro then
            self.log:info("hotkey", "单招模块未加载，无法切换模式")
            return
        end
        local enable = not self.micro.enabled
        self.micro:setEnabled(enable)
        self.micro:reset()
        self.executor:reset()
        self.log:info("hotkey", "当前模式状态：%s", LogText.modeName(self:modeStateKey()))
        return
    end

end

-- 写盘保存后清空内存中的学习数据与缓存；下次按需从磁盘重新加载
function Main:clearMemoryData()
    self.data = {}
    self.micro_seed_cache = {}
    self.policy_logged = {}
    if self.micro_pool then
        self.micro_pool.cache = {}
        self.micro_pool._pick_cache = {}
        self.micro_pool._pending_burn = {}
        self.micro_pool._damage_windows = {}
    end
    if self.flying_pool then
        self.flying_pool.cache = {}
        self.flying_pool._pick_cache = {}
        self.flying_pool._pending_burn = {}
        self.flying_pool._damage_windows = {}
    end
    if self.transition_pool then self.transition_pool.cache = {} end
    if self.flying_whitelist then self.flying_whitelist.cache = {} end
    if self.learner then
        self.learner.arms = {}
        self.learner.totals = {}
    end
    collectgarbage("collect")
end

function Main:onDelete(now)
    if self.mode == "learning" then
        self.learning = false
        local count = self.miner:flushAll(now)
        self.miner:reset()
        self:saveAll("学习结束")
        self:setMode("fixed", now)
        self:clearMemoryData()
        self.log:info("mode", "原生学习结束：结算 %d 条连招，当前模式状态：%s",
            count, LogText.modeName(self:modeStateKey()))
    elseif self.mode == "fixed" then
        self:saveAll("代理出招迭代保存")
        self:clearMemoryData()
        -- 代理模式按 Delete 迭代出招时同时开启学习
        self.learning_in_fixed = true
        self.config.micro_observe_combos = true
        if self.micro then self.micro:setPaused(false) end
        self.log:info("mode", "迭代代理模式：迭代出招/检查点已更新，同时开启学习")
    else
        self.log:info("mode", "当前已关闭")
    end
end

function Main:setMode(mode, now)
    -- 切换模式前先把进行中的回放结算掉，避免战果丢失
    for ptr in pairs(self.executor.states) do
        self.executor:abort(ptr, "mode_switch", now)
    end
    self.mode = mode
    self.config.mode = mode
    self.executor:reset()
    if self.micro then self.micro:reset() end
    self.adapter:reset()
    self:resetPartyLoss()
    if mode == "fixed" then self.learning = false end
    if mode ~= "fixed" then self.learning_in_fixed = false end
    self.repeat_seen = {}
    self.observe_states = {}
    self.log:info("mode", "当前模式 → %s", LogText.modeName(self:modeStateKey()))
end

-- 定位并预写 loader-config.json；loader 只在启动时读取
function Main:resolveLoaderConfig()
    local configured = self.config.loader_config_path or "loader-config.json"
    local candidates = { configured }
    if configured == "loader-config.json" then
        candidates = {
            "loader-config.json",
            "../loader-config.json",
            "../../loader-config.json",
        }
    end
    for _, path in ipairs(candidates) do
        if self.core.loadFile(path) then return path end
    end
    return nil
end

function Main:setLoaderLogging(enabled)
    local path = self:resolveLoaderConfig()
    if not path then return false, "not_found" end

    local text = self.core.loadFile(path)
    if not text then return false, "load_failed" end

    text = text:gsub('("logfile"%s*:%s*)%a+', '%1' .. tostring(enabled))
    local level = enabled and "INFO" or "ERROR"
    text = text:gsub('("logLevel"%s*:%s*)"[^"]*"', '%1"' .. level .. '"')

    local ok, err = self.core.writeFileAtomic(path, text)
    if not ok then
        self.log:error("loader_config", "保存 %s 失败: %s", path, tostring(err))
        return false, err
    end
    return true
end

function Main:reloadConfig()
    package.loaded["ai.config"] = nil
    local ok, cfg = pcall(require, "ai.config")
    if not ok or type(cfg) ~= "table" then
        self.log:error("reload", "配置重载失败: %s", tostring(cfg))
        return
    end

    -- 保留运行时模式、单招观察开关与自动代理学习热开关，避免热重载把运行时状态重置
    local keep_mode = self.mode
    local keep_observe = self.config.micro_observe_combos == true
    local keep_auto_proxy = self.auto_proxy_learning
    self.config = cfg
    self._hot = nil
    self._obsMaxDist = nil
    self._obsRestoreDist = nil
    cfg.mode = keep_mode
    cfg.micro_observe_combos = keep_observe
    if keep_auto_proxy ~= nil then self.auto_proxy_learning = keep_auto_proxy end
    self.log:configure(cfg)
    if cfg.frame_dt then self.clock.frame_dt = cfg.frame_dt end
    self.store:setConfig(cfg)
    self.miner:setConfig(cfg)
    self.learner:setConfig(cfg)
    self.policy:setConfig(cfg)
    self.executor:setConfig(cfg)
    self.report:setConfig(cfg)
    self.adapter:setConfig(cfg)

    if self.micro then
        self.micro:setConfig(cfg)
        if self.micro_pool then self.micro_pool:setConfig(cfg) end
        if self.flying_pool then self.flying_pool:setConfig(cfg) end
        self.micro:reset()
    else
        self:initMicro(cfg)
    end
    if self.micro then
        self.micro.flying_pool = self.flying_pool
        self.micro.transition_pool = self.transition_pool
        self.micro.flying_whitelist = self.flying_whitelist
        self.micro.isLearningRangeFn = function(mon) return self:inLearningRange(mon) end
    end
    if self.flying_whitelist then self.flying_whitelist.transition_pool = self.transition_pool end
    if self.micro_pool then self.micro_pool.transition_pool = self.transition_pool end
    if self.flying_pool then self.flying_pool.transition_pool = self.transition_pool end

    if self.flying_trace then
        self.flying_trace:setConfig(cfg)
    end
    if self.flying_whitelist then
        self.flying_whitelist:setConfig(cfg)
    end
    if self.transition_pool then
        self.transition_pool:setConfig(cfg)
    end

    if cfg.register_probe_enabled or cfg.register_learning_enabled then
        if self.probe then
            self.probe:setConfig(cfg)
        else
            local ok, Probe = pcall(require, "ai.register_probe")
            if ok and type(Probe) == "table" then
                self.probe = Probe.new(Core, cfg, self.log, self.adapter)
            end
        end
    else
        self.probe = nil
    end

    for _, d in pairs(self.data) do d.policy = nil end
    self.log:info("reload", "配置已重载（模式保持 %s）", LogText.modeName(self:modeStateKey()))
    self:hotConfig()
    self:applyPerfConfig(cfg)
end

-- 据点/营地地图静默：4 张城镇地图（config.town_maps）内除地图检测唤醒外全部功能静默
-- 通知 C++：营地静默期间暂停怪物钩子失败重试（离开静默立即允许重试）
function Main:setTownQuiet(quiet)
    quiet = quiet and true or false
    if self._town_quiet == quiet then return end
    self._town_quiet = quiet
    if type(MHW_AILearn_SetTownQuiet) == "function" then
        pcall(MHW_AILearn_SetTownQuiet, quiet)
    end
end

function Main:enterTownSilence(mapId)
    self.town_silent = true
    self:setTownQuiet(true)
    self.learning = false
    self.learning_in_fixed = false
    self.config.micro_observe_combos = false
    self.pendingInsertAt = nil
    self.pendingDeleteAt = nil
    if self.micro then self.micro:reset() end
    if self.executor then self.executor:reset() end
    if self.flying_trace then self.flying_trace:resetAll() end
    self.last_monsters = {}
    self.alive = {}
    self.guard_log = {}
    self.policy_logged = {}
    self.observe_states = {}
    self.observe_gates = {}
    self.micro_seed_cache = {}
    self.repeat_seen = {}
    self.last_status = 0
    self.last_map = mapId
    self.party_tick_frame = nil
    self.party_ok = false
    self.party_micro_acc = 0
    self.party_sample_acc = 0
    self.party_micro_direct_acc = 0
    self.party_sample_direct_acc = 0
end

-- 返回 true 表示本帧处于据点静默（调用方直接跳过所有其它逻辑）
function Main:townSilentTick(now)
    local adapter = self.adapter
    if not adapter or not adapter.mapId then return false end
    local towns = self.config.town_maps
    if not towns then return false end
    if self.town_silent then
        -- 静默中只保留地图检测唤醒：每 6 帧强制刷新一次地图 ID
        if (self.frame % 6) == 0 then
            local id = adapter:mapId(true) or 0
            if id > 0 and towns[id] ~= true then
                self.town_silent = false
                self:setTownQuiet(false)
                return false
            end
        end
        return true
    end
    if not adapter.ready then return false end
    -- 每 30 帧（约 0.5s）强制刷新一次地图，及时发现进入据点；其余帧直接用缓存地图 ID
    local id
    if (self.frame % 30) == 0 then
        id = adapter:mapId(true) or 0
    else
        id = adapter.map_id or 0
    end
    if id > 0 and towns[id] == true then
        self:enterTownSilence(id)
        return true
    end
    return false
end

-- 每帧调度用到的派生配置（配置只在启动/热重载时变化，缓存避免每帧 math.max/tonumber）
function Main:hotConfig()
    local h = self._hot
    if h then return h end
    local cfg = self.config
    h = {
        traceEvery = math.max(1, tonumber(cfg.flying_trace_every_n_frames) or 3),
        partyEvery = math.max(1, tonumber(cfg.party_every_n_frames) or 3),
        hotkeyEvery = math.max(1, tonumber(cfg.hotkey_every_n_frames) or 4),
        microEvery = math.max(1, cfg.micro_every_n_frames or 1),
        execEvery = math.max(1, cfg.executor_every_n_frames or 1),
        sampleEvery = math.max(1, cfg.sample_every_n_frames or 15),
        fixedSampleEvery = math.max(1, cfg.fixed_sample_every_n_frames or 5),
    }
    self._hot = h
    return h
end

-- 应用性能计时配置（启动/热重载共用）
function Main:applyPerfConfig(cfg)
    self._perfEnabled = cfg.perf_log_enabled == true and type(PerfNow) == "function"
    self._perfInterval = math.max(60, tonumber(cfg.perf_log_interval) or 600)
    self._perfSeg = self._perfEnabled and {} or nil
    if cfg.perf_log_enabled then
        if self._perfEnabled then
            self.log:perf("[性能] 每帧计时已启用，每 %d 帧输出一次", self._perfInterval)
        else
            self.log:perf("[性能] 每帧计时未启用（PerfNow 不可用）")
        end
    end
end

-- 性能分段累计：传入段起点，返回当前时间供下一段使用（未启用时 tSeg 为 nil 直接返回）
function Main:perfSegment(name, tSeg)
    if not tSeg then return nil end
    local now = PerfNow()
    local p = self._perfSeg
    if not p then
        p = {}
        self._perfSeg = p
    end
    p[name] = (p[name] or 0) + (now - tSeg)
    return now
end

-- 整帧性能采样：累计每帧耗时，每 _perfInterval 帧输出平均/峰值（仅 perf_log_enabled 时启用）
function Main:perfRecord(dt)
    local n = (self._perfFrames or 0) + 1
    self._perfFrames = n
    self._perfTotal = (self._perfTotal or 0) + dt
    if dt > (self._perfMax or 0) then self._perfMax = dt end
    local interval = self._perfInterval or 600
    if n >= interval then
        local avgUs = (self._perfTotal or 0) / n * 1e6
        local maxUs = (self._perfMax or 0) * 1e6
        self.log:perf("[性能] 每帧平均 %.2f µs | 峰值 %.2f µs | 样本 %d 帧", avgUs, maxUs, n)
        local seg = self._perfSeg
        if seg then
            local parts = {}
            for _, name in ipairs({ "town", "hotkeys", "trace", "party", "micro", "probe", "sample", "stale" }) do
                local v = seg[name]
                if v and v > 0 then
                    parts[#parts + 1] = string.format("%s=%.2f", name, v / n * 1e6)
                end
            end
            if #parts > 0 then
                self.log:perf("[性能] 分段平均 µs：%s", table.concat(parts, " "))
            end
            self._perfSeg = {}
        end
        self._perfFrames = 0
        self._perfTotal = 0
        self._perfMax = 0
    end
end

-- 每帧入口：可选性能计时（默认关闭；开启时统计整帧平均/峰值耗时）
function Main:tick()
    if not self._perfEnabled then return self:tickInner() end
    local t0 = PerfNow()
    local ok, err = pcall(self.tickInner, self)
    local dt = PerfNow() - t0
    if not ok then error(err) end
    self:perfRecord(dt)
end

function Main:tickInner()
    if not self.ready then return end

    local perf = self._perfEnabled
    local tSeg = perf and PerfNow() or nil
    self.frame = self.frame + 1
    local now = self.clock:tick()

    -- engine 可能比本脚本晚加载；未就绪时每 2 秒重试一次
    if not self.adapter.ready and now - (self.last_adapter_try or 0) > 2 then
        self.last_adapter_try = now
        pcall(function() self.adapter:init() end)
    end

    local hot = self._hot or self:hotConfig()
    -- 据点/营地 4 张地图：仅每 30 帧检查进入（townSilentTick 内部强制刷新地图），静默中每 6 帧检查离开
    if (self.frame % 30) == 0 or (self.town_silent and (self.frame % 6) == 0) then
        if self:townSilentTick(now) then
            if perf then self:perfSegment("town", tSeg) end
            return
        end
    end
    if self.town_silent then
        if perf then self:perfSegment("town", tSeg) end
        return
    end
    if perf then tSeg = self:perfSegment("town", tSeg) end

    if (self.frame % hot.hotkeyEvery) == 0 then
        self:hotkeys(now)
    end
    if perf then tSeg = self:perfSegment("hotkeys", tSeg) end

    -- 兼容保留：若设置了延迟自动切换学习状态，到点执行（等效按 Insert）
    if self.pendingInsertAt and now >= self.pendingInsertAt then
        self.pendingInsertAt = nil
        self.last_key = now
        self:handleInsert(now)
    end

    -- 地图切换后延迟到点自动执行一次 Del（结算记录、写盘保存并切换到代理模式）
    if self.pendingDeleteAt and now >= self.pendingDeleteAt then
        self.pendingDeleteAt = nil
        if self:hasLearnedDataForMonsters(self.last_monsters or {}) then
            self.last_key = now
            self:onDelete(now)
            -- 自动 Del 已先结算保存并切换代理模式，这里再清理换图残留的运行缓存
            if self.flying_trace then self.flying_trace:resetAll() end
            self.repeat_seen = {}
            self.alive = {}
            self.last_monsters = {}
            self.guard_log = {}
            self.policy_logged = {}
            self.micro_seed_cache = {}
            self.last_status = 0
            collectgarbage("collect")
        else
            self.log:info("map", "地图切换后无怪物学习数据，跳过自动 Del（保持学习模式）")
        end
    end

    if self.mode == "off" then return end

    local cfg = self.config

    -- 飞行高度状态追踪降频运行（仅内存；白名单统计/飞行判定依赖）
    local traceActive = self.learning or self.mode == "fixed" or self.learning_in_fixed
    if traceActive and self.flying_trace and (self.frame % hot.traceEvery) == 0 then
        self:traceFlying(now)
    end
    -- 白名单摘要检查/打印降频到每 30 帧（其内部仍按 flying_whitelist_print_interval 秒节流）
    if traceActive and self.flying_trace and self.flying_whitelist and cfg.flying_whitelist_enabled ~= false
        and (self.frame % 30) == 0 then
        self.flying_whitelist:tick(now, self:observedMonsters())
    end
    if perf then tSeg = self:perfSegment("trace", tSeg) end

    -- 固化代理每帧执行；单招独立拦截开启时走 micro，否则走连招 + 桥梁窗口
    if self.mode == "fixed" then
        -- 单招/桥梁路径：按 party_every_n_frames 降频读取全队受击（增量累积，伤害总量不丢）
        if self:isMicroPartyActive() then
            if (self.frame % hot.partyEvery) == 0 then
                self:partyTick()
            else
                -- 标记本帧已处理（本帧增量为 0），避免消费方回退到 direct partyLoss 读帧
                self.party_tick_frame = self.frame
            end
        end
        if perf then tSeg = self:perfSegment("party", tSeg) end
        if self.micro and self.micro.enabled then
            if (self.frame % hot.microEvery) == 0 then
                self:microFrame(now, true)
            end
        else
            if (self.frame % hot.execEvery) == 0 then
                self:executorFrame(now)
            end
            if self.micro and self.micro:hasBusy() and (self.frame % hot.microEvery) == 0 then
                self:microFrame(now, false)
            end
        end
        if perf then tSeg = self:perfSegment("micro", tSeg) end
    end

    if self.probe then
        self.probe:tick(self.last_monsters, now)
    end
    if perf then tSeg = self:perfSegment("probe", tSeg) end

    local every = hot.sampleEvery
    if self.mode == "fixed" and self.learning_in_fixed then
        every = hot.fixedSampleEvery
    end
    if (self.frame % every) ~= 0 then
        return
    end

    self:sample(now)
    if perf then tSeg = self:perfSegment("sample", tSeg) end
    self:stale(now)
    if perf then tSeg = self:perfSegment("stale", tSeg) end
end

return Main
