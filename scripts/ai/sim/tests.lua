-- ai/sim/tests.lua
-- =============================================================================
-- 纯 Lua 离线测试：不依赖游戏、不写真实存档（store 往返测试使用系统临时目录并在结束后清理）
-- 运行：在 mod 根目录执行  lua Lua/ai/sim/run.lua
-- 也可在游戏内按 F10 触发（结果打印到代理台）
-- =============================================================================

local Core = require("ai.core")
local Scoring = require("ai.scoring")
local Learner = require("ai.learner")
local Miner = require("ai.miner")
local Policy = require("ai.policy")
local Executor = require("ai.executor")
local Store = require("ai.store")

local Tests = {}
local results = {}

-- -----------------------------------------------------------------------------
-- 测试基础设施
-- -----------------------------------------------------------------------------

local function newConfig()
    return {
        frame_dt = 1 / 60,
        -- miner
        min_combo_len = 4,
        max_combo_len = 20,
        min_combo_damage = 0.01,
        min_leading_trim = true,
        max_combos_per_monster = 24,
        -- scoring
        score_damage_weight = 80,
        score_hit_count_weight = 20,
        score_damage_threshold = 0.80,
        score_damage_bonus_high = 2.0,
        score_damage_bonus_max = 2.2,
        score_low_damage_penalty = 0.85,
        score_hit_rate_base = 1.3,
        score_min_hit_rate_factor = 0.5,
        score_huge_damage_threshold = 0.25,
        score_huge_damage_multiplier = 1.5,
        score_kill_bonus = 100,
        prior_score = 20,
        prior_weight = 2,
        -- learner
        bandit = "ucb1",
        ucb_c = 35,
        epsilon = 0.15,
        arm_prior_trials = 1,
        arm_decay = 1,
        -- policy
        max_policy_combos = 9,
        policy_min_score = 5,
        safe_pool_size = 8,
        RiskActionPool = { DEFAULT = {} },
        ForbiddenFSM = { [0] = true, [1] = true },
        version_tag = "test",
        -- executor
        intercept_cooldown = 3.5,
        step_timeout = 3.0,
        max_stuck = 2,
        bridge_chance = 0,
        repeat_chance = 0,
        repeat_high_damage = 0.25,
        repeat_high_damage_chance = 0,
        random_abort_chance = 0,
        random_jump_chance = 0,
        rest_time = 1.0,
        write_grace = 0.8,
        intercepts_per_minute = 0,
        max_intercept_distance = 7000,
        -- store（仅 store 测试会使用临时 data_dir）
        backup_count = 0,
        single_target_damage = true,
        town_maps = {},
    }
end

local function newLog()
    return {
        info = function() end,
        debug = function() end,
        error = function() end,
        event = function() end,
        configure = function() end,
        setClock = function() end,
    }
end

-- 存储往返测试使用系统临时目录并在结束后清理，避免在 mod 目录生成测试数据
local function newTempDataDir(tag)
    local base = os.getenv("TEMP") or os.getenv("TMP") or "."
    base = tostring(base):gsub("\\", "/")
    return string.format("%s/mhwai6_selftest_%s_%d_%d",
        base, tostring(tag), os.time(), math.random(100000, 999999))
end

local function cleanupTestStore(store, dir)
    if store then
        os.remove(store:monsterPath("em090_00"))
        os.remove(store:backupPath("em090_00", 1))
        os.remove(store:backupPath("em090_00", 2))
        os.remove(store.index_path)
    end
    if lfs and lfs.rmdir then
        pcall(lfs.rmdir, dir .. "/monsters")
        pcall(lfs.rmdir, dir)
    end
end

-- 存储测试临时开启写盘开关（默认仅内存保存），测试结束后恢复，避免影响其它用例
local function withDiskEnabled(fn)
    local prevCore = Core.diskEnabled
    local prevGlobal = _G.MHW_AILearn_DiskEnabled
    Core.diskEnabled = true
    _G.MHW_AILearn_DiskEnabled = true
    local ok, err = pcall(fn)
    Core.diskEnabled = prevCore
    _G.MHW_AILearn_DiskEnabled = prevGlobal
    if not ok then error(err, 0) end
end

local function test(name, fn)
    results[#results + 1] = { name = name, fn = fn }
end

local function eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s 期望 %s，实际 %s", msg or "", tostring(expected), tostring(actual)), 2)
    end
end

local function near(actual, expected, eps, msg)
    eps = eps or 1e-6
    if type(actual) ~= "number" or math.abs(actual - expected) > eps then
        error(string.format("%s 期望约 %s，实际 %s", msg or "", tostring(expected), tostring(actual)), 2)
    end
end

local function truthy(v, msg)
    if not v then error(msg or "期望为真", 2) end
end

local function falsy(v, msg)
    if v then error(msg or "期望为假", 2) end
end

-- -----------------------------------------------------------------------------
-- 1. 时钟 / 序列化
-- -----------------------------------------------------------------------------

test("时钟单调递增", function()
    local clock = Core.newClock({ frame_dt = 0.01 })
    local last = clock:now()
    for _ = 1, 200 do
        clock:tick()
        local t = clock:now()
        truthy(t >= last, "时钟出现回退")
        last = t
    end
end)

test("确定性序列化可往返", function()
    local data = {
        a = 1,
        b = { 1, 2, 3 },
        c = "文本",
        d = true,
        e = { x = 1.5, y = -2 },
    }
    local src = "return " .. Core.encode(data)
    local loader = loadstring or load
    local chunk = assert(loader(src))
    local back = chunk()
    eq(back.a, 1, "a")
    eq(#back.b, 3, "b 长度")
    eq(back.b[2], 2, "b[2]")
    eq(back.c, "文本", "c")
    eq(back.d, true, "d")
    near(back.e.x, 1.5, 1e-9, "e.x")
    eq(back.e.y, -2, "e.y")
end)

test("序列化顺序稳定", function()
    local a = Core.encode({ z = 1, a = 2, [1] = 3 })
    local b = Core.encode({ a = 2, [1] = 3, z = 1 })
    eq(a, b, "相同数据应产生相同文本")
end)

-- -----------------------------------------------------------------------------
-- 2. 评分
-- -----------------------------------------------------------------------------

test("评分：伤害越高分越高", function()
    local cfg = newConfig()
    local low = { total_p_loss = 0.10, total_m_loss = 0, hits = 1, len = 3, duration = 3, is_dead = false }
    local high = { total_p_loss = 0.50, total_m_loss = 0, hits = 3, len = 3, duration = 3, is_dead = false }
    truthy(Scoring.compute(high, cfg) > Scoring.compute(low, cfg), "高伤应更高分")
end)

test("评分：致死加成", function()
    local cfg = newConfig()
    local normal = { total_p_loss = 0.50, total_m_loss = 0, hits = 3, len = 3, duration = 3, is_dead = false }
    local killed = { total_p_loss = 0.50, total_m_loss = 0, hits = 3, len = 3, duration = 3, is_dead = true }
    truthy(Scoring.compute(killed, cfg) > Scoring.compute(normal, cfg), "致死应更高分")
end)

test("评分：高伤倍率与大伤害倍率", function()
    local cfg = newConfig()
    local low = { total_p_loss = 0.50, hits = 2, len = 4, max_hit = 0.10, is_dead = false }
    local high = { total_p_loss = 1.00, hits = 2, len = 4, max_hit = 0.10, is_dead = false }
    local huge = { total_p_loss = 0.50, hits = 2, len = 4, max_hit = 0.30, is_dead = false }
    truthy(Scoring.compute(high, cfg) > Scoring.compute(low, cfg), "高伤倍率应生效")
    truthy(Scoring.compute(huge, cfg) > Scoring.compute(low, cfg), "大伤害倍率应生效")
end)

test("评分：贝叶斯收缩", function()
    local cfg = newConfig()
    local few = Scoring.adjusted(80, 1, cfg)
    local many = Scoring.adjusted(80, 10, cfg)
    truthy(many > few, "样本多应更接近实测分")
    truthy(few > 20, "单样本不应直接等于实测分")
end)

-- -----------------------------------------------------------------------------
-- 3. 连招挖掘
-- -----------------------------------------------------------------------------

test("挖掘：四条动作组成连招", function()
    local cfg = newConfig()
    local miner = Miner.new(Core, cfg, newLog())
    local combos = {}
    miner:setSink(function(c) combos[#combos + 1] = c end)

    local ptr = 0x10000
    local id = "em090_00"
    local t = 0

    miner:observe({ ptr = ptr, mon_id = id, fsm = 93, p_loss = 0, m_loss = 0, distance = 500 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 93, p_loss = 0.2, m_loss = 0, distance = 500 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 94, p_loss = 0, m_loss = 0, distance = 500 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 94, p_loss = 0.1, m_loss = 0, distance = 500, player_dead = true }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 129, p_loss = 0, m_loss = 0, distance = 500 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 161, p_loss = 0, m_loss = 0, distance = 500 }, t)
    t = t + 0.5

    local combo = miner:flush(ptr, t)
    truthy(combo ~= nil, "应结算出一条连招")
    eq(#combos, 1, "回调次数")
    eq(#combo.sequence, 4, "序列长度")
    eq(combo.sequence[1], 93, "第1招")
    eq(combo.sequence[2], 94, "第2招")
    eq(combo.sequence[3], 129, "第3招")
    eq(combo.sequence[4], 161, "第4招")
    near(combo.total_p_loss, 0.3, 1e-6, "总伤害")
    eq(combo.hits, 2, "命中招数")
    truthy(combo.is_dead, "应记录玩家致死")
    truthy(combo.score > 0, "分数应为正")
end)

test("挖掘：剔除起手废招后不足长度则丢弃", function()
    local cfg = newConfig()
    local miner = Miner.new(Core, cfg, newLog())
    local combos = {}
    miner:setSink(function(c) combos[#combos + 1] = c end)

    local ptr = 0x10001
    local id = "em090_00"
    local t = 0

    miner:observe({ ptr = ptr, mon_id = id, fsm = 100, p_loss = 0, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 101, p_loss = 0, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 101, p_loss = 0.2, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 102, p_loss = 0, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 102, p_loss = 0.1, m_loss = 0 }, t)
    t = t + 0.5

    local combo = miner:flush(ptr, t)
    eq(combo, nil, "剔除废招后只剩 2 招，应丢弃")
    eq(#combos, 0, "不应有回调")
end)

test("挖掘：禁用动作作为断档", function()
    local cfg = newConfig()
    local miner = Miner.new(Core, cfg, newLog())
    local combos = {}
    miner:setSink(function(c) combos[#combos + 1] = c end)

    local ptr = 0x10002
    local id = "em090_00"
    local t = 0

    miner:observe({ ptr = ptr, mon_id = id, fsm = 93, p_loss = 0, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 93, p_loss = 0.1, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 94, p_loss = 0, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 94, p_loss = 0.1, m_loss = 0 }, t)
    t = t + 0.5
    miner:observe({ ptr = ptr, mon_id = id, fsm = 1, p_loss = 0, m_loss = 0 }, t) -- 禁用动作
    t = t + 0.5

    miner:flush(ptr, t)
    eq(#combos, 0, "长度为 2 的链应被丢弃")
end)

-- -----------------------------------------------------------------------------
-- 4. 选择器
-- -----------------------------------------------------------------------------

test("选择器：正反馈后偏向该连招", function()
    local cfg = newConfig()
    local learner = Learner.new(Core, cfg, newLog())
    local candidates = {
        { key = "a", score = 50 },
        { key = "b", score = 60 },
    }

    for _ = 1, 10 do learner:record("m", "a", 0.9) end

    local countA = 0
    for _ = 1, 30 do
        local chosen = learner:select("m", candidates)
        if chosen.key == "a" then countA = countA + 1 end
    end
    truthy(countA >= 20, "正收益的连招应占多数，实际 " .. tostring(countA))
end)

test("选择器：导入导出保持统计", function()
    local cfg = newConfig()
    local learner = Learner.new(Core, cfg, newLog())
    learner:record("m", "k", 0.5)
    local exported = learner:export("m")
    truthy(exported["k"] ~= nil, "应导出 key")
    truthy(exported["k"].trials > 0, "应导出 trials")

    local learner2 = Learner.new(Core, cfg, newLog())
    learner2:import("m", exported)
    local idx = learner2:index("m", "k")
    truthy(type(idx) == "number", "导入后应能计算指数")
end)

-- -----------------------------------------------------------------------------
-- 5. 策略
-- -----------------------------------------------------------------------------

test("策略：排序、起手与桥梁索引", function()
    local cfg = newConfig()
    local policy = Policy.new(Core, cfg, newLog())
    local data = { combos = {} }

    data.combos["93_94_129"] = {
        sequence = { 93, 94, 129 }, len = 3, score = 70, samples = 3,
        hits = 2, max_hit = 0.2, duration = 3, total_p_loss = 0.4, total_m_loss = 0,
    }
    data.combos["94_129_161"] = {
        sequence = { 94, 129, 161 }, len = 3, score = 50, samples = 2,
        hits = 2, max_hit = 0.1, duration = 3, total_p_loss = 0.2, total_m_loss = 0,
    }
    data.combos["0_1_2"] = {
        sequence = { 0, 1, 2 }, len = 3, score = 99, samples = 5,
        hits = 3, max_hit = 0.3, duration = 3, total_p_loss = 0.5, total_m_loss = 0,
    }

    local built = policy:build("em090_00", data)
    eq(#built.combos, 2, "禁用招式应被过滤")
    eq(built.combos[1][1], 93, "最高分应排第一")
    truthy(built.starter_map[93] ~= nil, "93 应为起手")
    truthy(built.bridge_map[129] ~= nil, "129 应出现在桥梁索引")
    eq(#built.bridge_map[129], 2, "129 应有两个桥梁位置")

    local candidates = Policy.candidates(built, 93)
    eq(#candidates, 1, "93 起手候选数")
    eq(candidates[1].group, 1, "候选组号")

    local ok = Policy.validate(built)
    truthy(ok, "策略校验应通过")
end)

test("策略：低分连招不进策略", function()
    local cfg = newConfig()
    local built = Policy.new(Core, cfg, newLog()):build("em090_00", {
        combos = {
            weak = { sequence = { 93, 94, 129 }, len = 3, score = 1, samples = 1 },
        },
    })
    eq(#built.combos, 0, "低于阈值不应入选")
end)

-- -----------------------------------------------------------------------------
-- 6. 执行器
-- -----------------------------------------------------------------------------

test("执行器：逐步回放并在结束时报收益", function()
    local cfg = newConfig()
    local writes = {}
    local io = {
        setFSM = function(_, fsm)
            writes[#writes + 1] = fsm
            return true
        end,
    }
    local executor = Executor.new(Core, cfg, newLog(), io, nil)
    executor:setClock(Core.newClock(cfg))

    local attempts = {}
    executor.onAttempt = function(mon_id, key, reward)
        attempts[#attempts + 1] = { mon_id = mon_id, key = key, reward = reward }
    end

    local policy = {
        mon_id = "em090_00",
        combos = { { 93, 94, 129 } },
        combo_keys = { "93_94_129" },
        combo_scores = { { score = 70 } },
        starter_map = { [93] = { 1 } },
        bridge_map = {},
        safe_pool = {},
    }

    local mon = {
        ptr = 0x10000, mon_id = "em090_00", fsm = 93,
        hp = 100, distance = 100, p_loss = 0, m_loss = 0, dead = false,
    }
    local player = { hp = 100, dead = false }

    executor:update(mon, player, policy, 0)
    truthy(executor:isIntercepting(mon.ptr), "应进入代理状态")
    eq(#writes, 0, "起手动作应自然播放，不立即写入")

    -- 起手结束（怪物切到 idle），推进第 2 步
    mon.fsm = 1
    executor:update(mon, player, policy, 0.5)
    eq(#writes, 1, "应写入第 2 步")
    eq(writes[1], 94, "第 2 步应为 94")

    -- 游戏切到 94
    mon.fsm = 94
    executor:update(mon, player, policy, 0.6)

    -- 这一步命中玩家
    mon.p_loss = 0.3
    executor:update(mon, player, policy, 1.0)
    mon.p_loss = 0

    -- 94 结束，推进第 3 步
    mon.fsm = 1
    executor:update(mon, player, policy, 1.1)
    eq(#writes, 2, "应写入第 3 步")
    eq(writes[2], 129, "第 3 步应为 129")

    mon.fsm = 129
    executor:update(mon, player, policy, 1.2)

    -- 129 结束，连招完成
    mon.fsm = 1
    executor:update(mon, player, policy, 1.6)

    eq(#attempts, 1, "应回报一次收益")
    eq(attempts[1].key, "93_94_129", "回报的连招 key")
    truthy(attempts[1].reward > 0, "造成伤害应得到正收益")
    eq(executor.stats.completed, 1, "完成计数")

    -- 休息结束后释放
    executor:update(mon, player, policy, 3.0)
    falsy(executor:isIntercepting(mon.ptr), "休息结束应释放状态")
end)

test("执行器：高伤复读一次且复读后的同一招不再复读", function()
    local cfg = newConfig()
    cfg.repeat_high_damage_chance = 1   -- 强制触发，便于断言
    local writes = {}
    local executor = Executor.new(Core, cfg, newLog(), {
        setFSM = function(_, fsm)
            writes[#writes + 1] = fsm
            return true
        end,
    }, nil)
    executor:setClock(Core.newClock(cfg))

    local policy = {
        mon_id = "em090_00",
        combos = { { 93, 94, 129 } },
        combo_keys = { "93_94_129" },
        combo_scores = { { score = 70 } },
        starter_map = { [93] = { 1 } },
        bridge_map = {},
        safe_pool = {},
    }
    local mon = { ptr = 0x10002, mon_id = "em090_00", fsm = 93, hp = 100, distance = 100,
        p_loss = 0, m_loss = 0, dead = false }
    local player = { hp = 100, dead = false }

    executor:update(mon, player, policy, 0)
    mon.fsm = 1
    executor:update(mon, player, policy, 0.5)   -- 写 94
    mon.fsm = 94
    executor:update(mon, player, policy, 0.6)

    mon.p_loss = 0.3                            -- 单招累计高伤
    executor:update(mon, player, policy, 1.0)
    mon.p_loss = 0

    mon.fsm = 1
    executor:update(mon, player, policy, 1.1)   -- 应复读 94
    eq(writes[2], 94, "高伤应复读刚结束的 94")
    eq(executor.stats.repeats, 1, "复读计数应为 1")

    mon.fsm = 94
    executor:update(mon, player, policy, 1.2)
    mon.fsm = 1
    executor:update(mon, player, policy, 1.6)   -- 复读后的同一招不应再次复读
    eq(writes[3], 129, "复读结束后应推进到 129")
    eq(executor.stats.repeats, 1, "同一招最多复读一次")
end)

test("执行器：step_min_time 内不推进下一招", function()
    local cfg = newConfig()
    cfg.step_min_time = 1.2
    local writes = {}
    local executor = Executor.new(Core, cfg, newLog(), {
        setFSM = function(_, fsm)
            writes[#writes + 1] = fsm
            return true
        end,
    }, nil)
    executor:setClock(Core.newClock(cfg))

    local policy = {
        mon_id = "em090_00",
        combos = { { 93, 94, 129 } },
        combo_keys = { "93_94_129" },
        combo_scores = { { score = 70 } },
        starter_map = { [93] = { 1 } },
        bridge_map = {},
        safe_pool = {},
    }
    local mon = { ptr = 0x10005, mon_id = "em090_00", fsm = 93, hp = 100, distance = 100,
        p_loss = 0, m_loss = 0, dead = false }
    local player = { hp = 100, dead = false }

    executor:update(mon, player, policy, 0)      -- 起手
    mon.fsm = 1
    executor:update(mon, player, policy, 0.5)    -- 起手未满 1.2s
    eq(#writes, 0, "不足最短停留时间不应推进")

    executor:update(mon, player, policy, 1.3)    -- 满 1.2s 后写 94
    eq(#writes, 1, "满最短停留时间后应写下一招")
    eq(writes[1], 94, "应写第 2 步 94")

    mon.fsm = 94
    executor:update(mon, player, policy, 1.4)    -- 确认进入 94
    mon.fsm = 1
    executor:update(mon, player, policy, 2.0)    -- 94 仅 0.6s
    eq(#writes, 1, "当前招未满最短停留时间不应推进")

    executor:update(mon, player, policy, 2.7)    -- 94 满 1.2s 后写 129
    eq(#writes, 2, "满最短停留时间后应推进")
    eq(writes[2], 129, "应写第 3 步 129")
end)

test("执行器：随机退出概率生效", function()
    local cfg = newConfig()
    cfg.random_abort_chance = 1
    local executor = Executor.new(Core, cfg, newLog(), {
        setFSM = function() return true end,
    }, nil)
    executor:setClock(Core.newClock(cfg))

    local policy = {
        mon_id = "em090_00",
        combos = { { 93, 94, 129 } },
        combo_keys = { "93_94_129" },
        combo_scores = { { score = 70 } },
        starter_map = { [93] = { 1 } },
        bridge_map = {},
        safe_pool = {},
    }
    local mon = { ptr = 0x10004, mon_id = "em090_00", fsm = 93, hp = 100, distance = 100,
        p_loss = 0, m_loss = 0, dead = false }
    local player = { hp = 100, dead = false }

    executor:update(mon, player, policy, 0)
    mon.fsm = 1
    executor:update(mon, player, policy, 0.5)
    falsy(executor:isIntercepting(mon.ptr), "随机退出后不应仍在代理")
    eq(executor.stats.aborted, 1, "应计一次放弃")
end)

test("执行器：禁用目标动作时放弃", function()
    local cfg = newConfig()
    local writes = 0
    local executor = Executor.new(Core, cfg, newLog(), {
        setFSM = function() writes = writes + 1 return true end,
    }, nil)
    executor:setClock(Core.newClock(cfg))

    local policy = {
        mon_id = "em090_00",
        combos = { { 93, 94, 0 } },
        combo_keys = { "93_94_0" },
        combo_scores = { { score = 70 } },
        starter_map = { [93] = { 1 } },
        bridge_map = {},
        safe_pool = {},
    }
    local mon = { ptr = 0x10003, mon_id = "em090_00", fsm = 93, hp = 100, distance = 100, p_loss = 0, m_loss = 0 }
    local player = { hp = 100, dead = false }

    executor:update(mon, player, policy, 0)
    mon.fsm = 1
    executor:update(mon, player, policy, 0.5)  -- 写 94
    mon.fsm = 94
    executor:update(mon, player, policy, 0.6)  -- 等待切换
    mon.fsm = 1
    executor:update(mon, player, policy, 1.0)  -- 下一步是 0，应放弃
    falsy(executor:isIntercepting(mon.ptr), "禁用动作应导致放弃")
    eq(writes, 1, "只应写入过一次")
end)

-- -----------------------------------------------------------------------------
-- 7. 持久化
-- -----------------------------------------------------------------------------

test("存储：保存/读取往返", function()
    if not (lfs and lfs.mkdir and lfs.attributes) then
        return -- 无 lfs 环境跳过
    end
    withDiskEnabled(function()
    local cfg = newConfig()
    local tmpDir = newTempDataDir("roundtrip")
    cfg.data_dir = tmpDir
    local store = Store.new(Core, cfg, newLog(), Core.newClock(cfg))
    local data = store:defaultData("em090_00")
    data.combos["93_94_129"] = {
        key = "93_94_129", sequence = { 93, 94, 129 }, len = 3,
        samples = 2, score = 42.5, best_score = 55, hits = 2,
        max_hit = 0.2, duration = 3, total_p_loss = 0.3, total_m_loss = 0,
        is_dead = false, first_seen = 1, last_seen = 2,
    }
    truthy(store:saveMonster("em090_00", data, "test"), "保存应成功")

    local back = store:loadMonster("em090_00")
    truthy(back ~= nil, "读取应成功")
    truthy(back.combos["93_94_129"] ~= nil, "连招应存在")
    eq(back.combos["93_94_129"].len, 3, "序列长度")
    near(back.combos["93_94_129"].score, 42.5, 1e-6, "分数")

    cleanupTestStore(store, tmpDir)
    end)
end)

test("存储：备份轮转与主文件损坏恢复", function()
    if not (lfs and lfs.dir and lfs.attributes) then return end
    withDiskEnabled(function()
    local cfg = newConfig()
    local tmpDir = newTempDataDir("backup")
    cfg.data_dir = tmpDir
    cfg.backup_count = 2
    local store = Store.new(Core, cfg, newLog(), Core.newClock(cfg))

    local data = store:defaultData("em090_00")
    data.combos["93_94_129"] = {
        key = "93_94_129", sequence = { 93, 94, 129 }, len = 3,
        samples = 1, score = 40, best_score = 40,
    }
    truthy(store:saveMonster("em090_00", data, "t1"), "第一次保存应成功")

    data.combos["93_94_129"].score = 50
    truthy(store:saveMonster("em090_00", data, "t2"), "第二次保存应成功")
    truthy(lfs.attributes(store:backupPath("em090_00", 1)) ~= nil, "应生成 bak1")

    os.remove(store:monsterPath("em090_00"))
    local recovered = store:loadMonster("em090_00")
    truthy(recovered ~= nil, "主文件缺失时应从备份恢复")
    near(recovered.combos["93_94_129"].score, 40, 1e-6, "应恢复到上一次保存")

    cleanupTestStore(store, tmpDir)
    end)
end)

-- -----------------------------------------------------------------------------
-- 运行器
-- -----------------------------------------------------------------------------

function Tests.run()
    local report = {}
    local passed, failed = 0, 0

    -- 每次运行都重新执行用例，便于游戏内反复按 F10 自检
    for _, case in ipairs(results) do
        local ok, err = pcall(case.fn)
        report[#report + 1] = { name = case.name, ok = ok, err = err }
        if ok then
            passed = passed + 1
        else
            failed = failed + 1
        end
    end

    print("[TEST] ================= Combo Learning v6 自检 =================")
    for _, r in ipairs(report) do
        if r.ok then
            print("[TEST] [PASS] " .. r.name)
        else
            print("[TEST] [FAIL] " .. r.name .. "  ->  " .. tostring(r.err))
        end
    end
    print(string.format("[TEST] 结果: %d 通过 / %d 失败 / %d 总计", passed, failed, passed + failed))
    print("[TEST] ===========================================================")

    return failed == 0, failed, passed + failed
end

return Tests
