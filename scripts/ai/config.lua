-- ai/config.lua
-- =============================================================================
-- MHW-AILearn v6 —— 配置层
-- 所有可调参数集中于此；切换地图时自动热重载（F5 为自动代理学习开关，见 main.lua）
-- 设计原则：
--   1. 只放数据，不放逻辑；每个字段都有注释与默认值
--   2. learner / miner / policy / executor 均不硬编码数值，全部从这里取
--   3. 兼容 v5 配置字段名，老配置项仍可覆盖
-- =============================================================================

local Config = {}

-- 运行模式: "learning" 只记录与学习 | "fixed" 只代理复读 | "off" 完全停用
Config.mode = "learning"

-- 版本标记（写入策略对象，便于战报对照）
Config.version_tag = "v6.0.0_" .. os.time()

-- =============================================================================
-- 1. 采样与时钟
-- =============================================================================
Config.sample_every_n_frames = 20   -- 学习模式每 N 帧采样一次（60fps 下约 3 次/秒）
Config.map_check_interval = 30      -- 地图 ID 刷新间隔（秒，非核心功能，降低开销）
Config.executor_every_n_frames = 1  -- 连招执行器每 N 帧运行一次（1=每帧；卡顿时调大）
Config.frame_dt = 1 / 60            -- 插值时钟的帧长（秒），仅影响时钟精度

-- =============================================================================
-- 2. 连招切分（Miner）与策略规模
-- =============================================================================
Config.max_combo_len = 20           -- 单条连招最多保留的动作数，超过则切段
Config.min_combo_len = 4            -- 少于该动作数的连招不学习
Config.min_combo_damage = 0.01      -- 整条连招对玩家造成的最小血量比例，低于该值丢弃
Config.min_leading_trim = false     -- 是否剔除起手前无伤害的招；false=断点后第一个动作就是起手
Config.combo_timeout = 4.5          -- 断档超过该时长后，下一个动作作为新连招的起手
Config.max_combos_per_monster = 24  -- 每个怪物最多保留的候选连招数，保存时按分数淘汰

-- 策略层
Config.max_policy_combos = 9        -- 固化策略最多取 Top N 组连招
Config.policy_min_score = 5         -- 低于该分数的连招不进策略
Config.safe_pool_size = 8           -- 连招策略的安全池最多保留的单招数
Config.dedupe_consecutive_fsm = true -- 策略构建时去掉连续相同的 fsm（避免写同一招造成重播）

-- =============================================================================
-- 3. 评分（Policy）
-- =============================================================================
-- Top9 连招评分：
--   damage_score = total_p_loss / sqrt(length) * W_DamageWeight * 高伤倍率
--   pressure_score = total_combo_hits * W_HitCountWeight
--   再乘命中率因子 / 大伤害倍率，致死加 KillBonus
Config.score_damage_weight = 80
Config.score_hit_count_weight = 20
Config.score_damage_threshold = 0.80
Config.score_damage_bonus_high = 2.0
Config.score_damage_bonus_max = 2.2
Config.score_low_damage_penalty = 0.85
Config.score_hit_rate_base = 1.3
Config.score_min_hit_rate_factor = 0.5
Config.score_huge_damage_threshold = 0.25
Config.score_huge_damage_multiplier = 1.5
Config.score_kill_bonus = 100

-- 贝叶斯收缩：样本少时向先验收缩，避免单次偶然高分
Config.prior_score = 20             -- 样本为 0 时的先验分数
Config.prior_weight = 2             -- 先验的等效样本数（越大越保守）

-- =============================================================================
-- 4. 选择器（Bandit）
-- =============================================================================
Config.bandit = "ucb1"              -- 选择算法："ucb1" | "epsilon" | "greedy"
Config.ucb_c = 35                   -- UCB 探索系数（分数尺度为 0~100，越大越爱探索）
Config.epsilon = 0.15               -- epsilon-greedy 的随机探索概率
Config.arm_prior_trials = 1         -- 每个臂的虚拟试验次数（防止除零与过早利用）
Config.arm_decay = 0.995            -- 每次回放后旧统计的衰减系数，用于适应版本变化

-- =============================================================================
-- 5. 连招回放/代理（Executor，micro_enabled=false 时使用）
-- =============================================================================
Config.intercept_cooldown = 2.0     -- 一次代理结束后的冷却（秒）
Config.step_timeout = 6.0           -- 单步动作最长等待，超时放弃而不是强推下一招
Config.step_min_time = 1.2          -- 单步动作确认进入后最短保持时间（秒），不足不推进下一招
Config.max_stuck = 3                -- 写入后仍切不过去，最多重试几次
Config.bridge_chance = 0            -- 旧“整套结束再接桥”已移除，结束直接交还 AI
Config.safe_pool_chance = 0         -- 旧安全池过渡已停用
Config.fixed_status_interval = 30   -- 固化模式状态心跳间隔（秒，0 关闭）
Config.fixed_verbose = true         -- 固化模式打印「为什么没代理」的诊断日志
Config.fixed_learning = true        -- 固定模式用执行反馈强化已有连招评分（不新增连招）
Config.fixed_sample_every_n_frames = 10 -- 固定模式边学时的采样间隔（越小越能看清短招）
Config.repeat_chance = 0            -- 普通命中后复读上一招的概率（严格连招默认关闭）
Config.repeat_high_damage = 0.25    -- 单招累计打掉玩家该比例即视为高伤
Config.repeat_high_damage_chance = 0.5 -- 高伤后复读该招的概率（每招最多一次）
Config.repeat_cooldown = 2.0        -- 连招复读冷却（秒）：复读后需等待该时长才能再次复读
Config.random_abort_chance = 0.1    -- 每次真正推进前随机退出代理的概率
Config.random_jump_chance = 0       -- 随机跳转/脱离脚本的概率（严格连招默认关闭）
Config.rest_time = 0.8              -- 一套结束后的休息时长（秒）
Config.intercepts_per_minute = 6    -- 每分钟最多代理次数（降低可减少对自然动作的打断）
Config.max_intercept_distance = 7000 -- 代理距离上限（7000；简单阈值，不加 2000 滞回门；距离池仍四段，>4000 为 4000_plus）
Config.max_observe_distance = 7000   -- 学习观察距离上限：超过后关闭学习观察，必须回到 max_observe_restore_distance 内才恢复
Config.max_observe_restore_distance = 2000 -- 学习观察滞回恢复距离（超过 7000 关闭后 <2000 才重新生效；代理由 max_intercept_distance 简单判定）
Config.write_grace = 0.6            -- 写入后等待游戏切换的宽限（秒）
Config.face_player_after_combo = false -- 实验性：连招结束后把怪物转向玩家（未验证，可能抖动）

-- =============================================================================
-- 单招干预（Pure Micro）：单步派生 + Markov 安全池
-- =============================================================================
Config.micro_enabled = true          -- true=独立单招学习（默认）；false=连招模式
Config.micro_bridge_chance = 0.15    -- 连招每次推进时进入单招 A-B 桥梁的概率
Config.micro_every_n_frames = 1      -- 单招读帧间隔（1=每帧，2=每两帧；越大越省性能）
Config.micro_intercept_chance = 0.55 -- 每次可拦截动作有 55% 概率真的代理
Config.micro_skip_cooldown = 2.5     -- 跳过该动作后的冷却（秒），并重置连续代理计数
Config.micro_max_chain = 5           -- 连续拦截达到该次数后强制休息
Config.micro_chain_rest = 5.0        -- 连续拦截达上限后的强制交还时长（秒）
Config.micro_trigger_progress = 0.98 -- 动作进度达到该比例且接近尾声才允许拦截
Config.micro_trigger_time = 1.5      -- 完全读不到动作帧时的兜底时长（秒）
Config.micro_trigger_remaining_frames = 2 -- 剩余帧数不超过该值才允许拦截
Config.micro_trigger_remaining_ratio = 0 -- 剩余帧占比不超过该值才允许拦截（兼容不同帧长）
Config.micro_read_delay = 2.3         -- 接管写入 B 后延迟读取动作变化的时长（秒，≈单招代理冷却；避免动作值太快的招切换瞬间读不到）
Config.micro_heal_hold = 2.0           -- 检测到玩家回血后保持“回血中”状态的秒数（用于优先按最近回血玩家距离池选招）
Config.micro_min_action_time = 0.2   -- 动作开始后的最小观察时间（秒）
Config.micro_skip_nonattack = true   -- 开关：A 为 ForbiddenTHK 状态时不代理（原空伤害池/无伤害过滤已注释隔离）
-- 大招不接管：同一招窗口内同时命中 >= N 名玩家，且每人直接伤害 >= 最大生命比例，
-- 并且怪物自身未掉血（m_loss 累计为 0）时，判定为大招；仅跳过本次接管，学习/记录保持
Config.micro_big_move_guard = true
Config.micro_big_move_min_victims = 4
Config.micro_big_move_victim_loss = 0.5
Config.micro_big_move_require_no_self_loss = true
Config.micro_a_weight_gate = true    -- A 比例白名单门：样本足够后按伤害动作占比判定是否允许代理
Config.micro_a_min_samples = 5       -- A 明确样本（伤害动作+待机动作）达到该值才判定白名单
Config.micro_a_ratio_threshold = 0.5 -- 伤害动作 / (伤害动作+待机动作) >= 该值才允许代理
Config.micro_a_unknown_allow = false -- 样本不足（a_damage+a_idle < micro_a_min_samples）时不允许探索代理
Config.micro_a_damage_step = 4       -- A 直接命中一次增加的伤害动作权重（待机仍 +1，避免空招过多压占比）
Config.micro_a_idle_step = 1         -- A 自然出招未命中一次增加的待机动作权重
Config.micro_a_damage_cap = 51       -- A 攻击（伤害动作）权重上限（0-51）
Config.micro_a_idle_cap = 50         -- A 待机动作权重上限（0-50）
-- A 方向权重（仅前/后两个方向）：仿攻击/待机两个权重计数；前方 20-160°，后方 210-310°
Config.micro_a_dir_weight_gate = false -- 方向权重门：关闭（前后方向权重不设门阈值/不因此跳过探索，只叠权判断前/后向技能）
Config.micro_a_dir_min_samples = 5    -- 方向明确样本（前方+后方）达到该值才判定方向权重门
Config.micro_a_dir_ratio_threshold = 0.5 -- 当前方向权重 / (前方+后方) >= 该值才允许代理
Config.micro_a_dir_unknown_allow = false -- 方向样本不足时是否允许代理（同攻击/待机未知门）
Config.micro_a_dir_step = 1           -- 每个 A 在玩家对应方向出招一次，对应方向权重增加量
Config.micro_a_front_cap = 50         -- 前方权重上限（0-50）
Config.micro_a_back_cap = 51          -- 后方权重上限（0-51）
Config.micro_a_dir_weight_bonus = 0.05 -- 方向权重对代理概率的模糊加权强度（±0.05；只叠权判断前/后向，不做门阈值）
Config.micro_a_aoe_distance = 1000    -- 范围技能额外出招权重生效距离上限（0-1000）
Config.micro_a_aoe_weight_bonus = 0.05 -- 范围技能（前后方向权重都封顶）：玩家在左右/未知方位且近距离时额外 +0.05；前后方位按正常方向权重出招
Config.micro_learn_window = 2.6      -- 写入 B 后的学习窗口/超时结算（秒；须大于 micro_read_delay，给延迟读取留余量）
Config.micro_cooldown = 2.0          -- 一次拦截结束后的冷却（秒）
Config.micro_repeat_chance_initial = 0.52  -- 所有血量阶段高伤复读初始概率（阶段只影响递减值）
Config.micro_repeat_step_benevolent = 0.26 -- 阶段1（benevolent，>70%）每复读一次递减量
Config.micro_repeat_step_wounded = 0.20    -- 阶段2（wounded，<=70%）每复读一次递减量
Config.micro_repeat_step_low_hp = 0.16     -- 阶段3（low_hp，<=55%）每复读一次递减量
Config.micro_repeat_step_critical = 0.13   -- 阶段4（critical，<=25%）每复读一次递减量
Config.micro_repeat_delay = 3.5      -- 高伤复读延迟（秒）：到点后再写入 B 复读
Config.micro_repeat_damage = 0.25    -- 触发复读的玩家掉血比例
-- 伤害一致性校验：同一招（A→B）连续 N 次直接命中，若其中 >=bad 次与基准偏差超过 tolerance，
-- 视为其他招式伤害/读血误差导致的数据错误，该招重新视为过渡动作并跳过本次复读。
Config.micro_damage_consistency_enabled = true
Config.micro_damage_consistency_samples = 5    -- 一致性统计窗口样本数
Config.micro_damage_consistency_tolerance = 0.05 -- 允许的伤害上下浮动比例（5%）
Config.micro_damage_consistency_bad = 3        -- 窗口内偏差超过 tolerance 达到该次数即判为数据错误
Config.micro_prior_samples = 5       -- 黑龙学习机的先验样本数（平滑小样本，防止早期偶然高伤锁死）
Config.micro_strength = 1.65         -- 黑龙学习机的强度（高分候选加权）
Config.micro_orientation = 1         -- +1 虐玩家，-1 帮玩家
Config.micro_exploration = 0.4       -- 原始分布的保底探索比例（提高随机性）
Config.micro_self_weight = 0.25      -- 怪物掉血的惩罚权重（激进：允许换血）
Config.micro_burst_threshold = 0.15  -- 单窗口玩家掉血达到该值视为爆发
Config.micro_burst_bonus = 0.6       -- 爆发窗口的额外分数（不依赖击杀）
Config.micro_fallback_min_damage = 0.1 -- 全局兜底池的最低命中伤害

-- 命中 / 方向记录（方向只记录，不参与选招）
Config.micro_direction_enabled = true -- 是否记录四向：front/back/left/right
Config.micro_direction_yaw_offset = math.pi -- 实测四向整体反向，补 180°
Config.micro_direction_cache = 0.2   -- 方向计算结果缓存秒数（0=每帧刷新；降低四元数重复读取）
Config.micro_hit_threshold = 0.02    -- 单窗口玩家掉血达到该值算命中
Config.micro_hit_react_hold = 1.0    -- 玩家受击动作切入后，继续视为直接命中的保持时间（秒；期间通常排除 DoT）
Config.micro_hit_detect_cooldown = 21.0 -- 单招 A→B 命中检测冷却（秒）：A 命中（含无伤命中）后该时长内无需再检测 A 是否命中即可接 B；未命中且窗口过期则不接 B
Config.micro_damage_weight = 1.0     -- 普通伤害权重
Config.micro_aoe_weight = 1.8        -- 范围/大伤害权重
Config.micro_burst_weight = 2.0      -- 高爆发权重
Config.micro_distance_priority_bonus = 0.6 -- 当前距离池软优先加分
Config.micro_observe_combos = false  -- 观测原生/任意连招 A->B，降权写入距离池（由学习流程代理）
Config.micro_observe_confidence = 0.25 -- 观测样本的置信度

-- 防固化微调（选招侧，均在内存中生效，不增加写盘）
Config.micro_sample_half_life = 3600  -- 样本半衰期（秒；0=不按时间衰减，旧数据写新样本时才开始衰减）
Config.micro_diversity_penalty = 0.8  -- 最近被选过的 B 的临时降权强度
Config.micro_diversity_cooldown = 6.0 -- 多样性冷却时长（秒）
Config.micro_adaptive_exploration = true -- 最近选招过于集中时自动提高探索
Config.micro_adaptive_window = 12     -- 统计最近选招的条数
Config.micro_adaptive_min_history = 4 -- 历史条数达到该值才开始自适应
Config.micro_adaptive_boost = 0.2     -- 最近同招占比 100% 时的额外探索加成
Config.micro_exploration_min = 0.22   -- 所有阶段探索率的硬下限（含 critical）
Config.micro_exploration_max = 0.75   -- 自适应探索率上限
Config.micro_unsampled_chance = 0.15  -- 跨距离池试招概率（取当前候选外的已知 B）
Config.micro_react_hit_bonus = 0.5    -- 玩家受击/硬直时命中率项加分权重
-- 善良/恶意对称权重（a_good/a_evil → a_kind_tag）只做招式区分标签，不加入门控/出招评分/概率权重；
-- 不同阶段选招可直接读取 aKindTag/aKindTagged 标签使用（以下旧配置保留兼容，不再参与评分）
Config.micro_kind_weight = 1.0
Config.micro_kind_cross_weight = 0.6
Config.micro_kind_evil_cross_weight = 0.3
-- 异常/中毒等持续伤害（DoT）技能：首次出现时只识别当时的第一招并计入特殊技能权重 burn_weight，同一持续期间后续不算；
-- 该权重仅记录，不参与出招评分
Config.micro_burn_threshold = 0.005   -- 非直接掉血达到该值视为 DoT 出现
Config.micro_burn_min_duration = 8.0  -- 持续伤害持续达到该时长（秒）才判定为异常技能（延迟二段等短时伤害不算）
Config.micro_burn_dot_hold = 3.0      -- 最近一次 DoT 掉血后超过该时长视为已退出持续掉血异常（用于 +0.05 概率加成判定）
Config.micro_burn_hold = 10.0         -- 退出持续掉血异常后的标签学习冷却（秒），冷却结束后再进入才重新识别起始招
Config.micro_burn_prob_bonus = 0.03   -- 玩家无持续掉血异常状态时：异常标签技能最终出招概率绝对 +0.03（不影响评分权重）
Config.micro_kind_good_step = 2       -- 命中但无直接伤害：善良竞速权重 +2
Config.micro_kind_evil_step = 1       -- 造成直接伤害：恶意竞速权重 +1
Config.micro_kind_good_cap = 51       -- 善良竞速权重封顶（先到者标记为善良招式）
Config.micro_kind_evil_cap = 50       -- 恶意竞速权重封顶（先到者标记为恶意招式）
-- 善良阶段“多元化善良评分”（仅 benevolent / orientation<0 生效，作为独立正向加分）
Config.micro_kind_zero_hp_weight = 1.0    -- 零掉血窗口率（samples-hits）权重
Config.micro_kind_low_damage_weight = 0.6 -- 低伤害率（平均伤害越低越善良）权重
Config.micro_kind_damage_ref = 0.15       -- 平均伤害达到该值时低伤害率记 0
Config.micro_kind_miss_weight = 0.8       -- 完全未命中/无接触率权重（扣除命中无伤后剩余无伤窗口）
Config.micro_kind_low_burst_weight = 0.4  -- 低爆发率权重（samples 中 bursts 占比越低越善良）
Config.micro_kind_low_maxhit_weight = 0.4 -- 低单次最大伤害率权重（max_hit 越低越善良）
Config.micro_kind_maxhit_ref = 0.30       -- max_hit 达到该值时低单次伤害率记 0
Config.micro_kind_low_hp_threshold = 0.5  -- 玩家血量比例不大于该值时启用低血保护
Config.micro_kind_low_hp_protect = 1.5    -- 低血保护倍率（放大善良评分）
Config.micro_kind_heal_protect = 1.3      -- 玩家正在回血时善良评分保护倍率
Config.micro_kind_react_protect = 1.2     -- 玩家处于受击/硬直时善良评分保护倍率
-- 恶意阶段“有伤害学习细化评分”（仅 orientation>0 生效，作为独立正向加分，与善良评分对称）
Config.micro_heavy_threshold = 0.25        -- 高伤窗口阈值（玩家掉血比例）
Config.micro_damage_avg_weight = 0.6       -- 平均伤害权重（按 micro_kind_damage_ref 归一化）
Config.micro_damage_burst_weight = 0.6     -- 爆发窗口占比权重
Config.micro_damage_heavy_weight = 0.6     -- 高伤窗口占比权重
Config.micro_damage_maxhit_weight = 0.5    -- 单次最大伤害权重
Config.micro_damage_hitrate_weight = 0.4   -- 命中率权重
Config.micro_damage_zero_penalty = 0.8     -- 零掉血窗口率惩罚
Config.micro_damage_kind_penalty = 0.6     -- 命中无伤权重惩罚
Config.micro_damage_low_hp_threshold = 0.5 -- 玩家血量比例不大于该值时启用伤害加成
Config.micro_damage_low_hp_mult = 1.4      -- 玩家低血时伤害评分倍率
Config.micro_damage_heal_mult = 1.3        -- 玩家正在回血时伤害评分倍率
Config.micro_damage_react_mult = 1.2       -- 玩家处于受击/硬直时伤害评分倍率

-- =============================================================================
-- 飞行高度状态追踪（仅内存；不写 CSV/不打印 [飞行] 日志；供白名单与飞行判定使用）
-- =============================================================================
-- 飞行高度状态追踪（仅内存，无日志写盘/代理台打印；供白名单与飞行判定使用）
Config.flying_trace_max_distance = 7000    -- 超过该距离：关闭该怪飞行观察学习（死亡回营地/路途过远+坡度噪声）
Config.flying_trace_restore_distance = 2000 -- 关闭后必须回到 < 该值（回战场）才恢复观察；关闭后 2000~7000 仍不学习
Config.flying_observe_interval = 0.2       -- 白名单定时观察间隔（秒；0.2 接近旧离线整文件采样密度，不写盘）
Config.flying_trace_every_n_frames = 5     -- 高度状态追踪每 N 帧运行一次（1=每帧；越大越省，12Hz@60fps）

-- 飞行白名单在线推演（只统计/保存白名单，不改学习/选招）
-- dy >= air_dy 记飞行样本；dy < ground_dy 记地面样本；中间 (100~201) 忽略
Config.flying_whitelist_enabled = true
Config.flying_whitelist_air_dy = 201
Config.flying_whitelist_ground_dy = 100
Config.flying_whitelist_air_step = 1       -- dy>=air_dy 时飞行权重 +step
Config.flying_whitelist_ground_step = 1    -- dy<ground_dy 时地面权重 +step；中间 (100~201) 忽略
Config.flying_whitelist_air_cap = 51       -- 飞行权重上限（0-51）
Config.flying_whitelist_ground_cap = 50    -- 地面权重上限（0-50）
Config.flying_whitelist_air_ratio = 0.5    -- 飞行权重 / (飞行权重+地面权重) >= 该值才进入白名单
Config.flying_whitelist_min_samples = 5    -- 明确样本（飞行权重+地面权重）至少达到该值才进入白名单
Config.flying_whitelist_print_interval = 30 -- 白名单变更加总打印间隔（秒，0 关闭）
-- Config.flying_whitelist_dir = "data/flying_whitelist" -- 可选；默认 <data_dir>/flying_whitelist

-- 过渡动作池：记录学习没有命中/没有伤害的 A 动作（按怪物 id 分文件），选招时排除这些 A
Config.transition_pool_enabled = true
Config.transition_min_action_time = 0.2    -- A 动作持续达到该时长才结算入池/移除
-- Config.transition_pool_dir = "data/transition" -- 可选；默认 <data_dir>/transition

-- 多人：连招与单招学习都统计全队伍受击（队友受击也计伤害/命中）；
-- 关闭或读不到队伍时回退本地玩家掉血
Config.party_hp_enabled = true
Config.party_every_n_frames = 3      -- 多人队伍 HP 每 N 帧读取一次（增量累积不丢伤害；越大越省）
-- 随从猫识别探测（临时诊断）：低频打印槽位布局与槽位/实体原始内存，联机对比 1~2 人（有随从猫）与 3~4 人（无随从猫）后确定猫特征，确认后可关闭
Config.party_probe_enabled = true
Config.party_probe_interval = 10.0    -- 探测日志最小间隔（秒）
Config.party_probe_max = 120          -- 最多输出探测次数
Config.party_player_min_hp_max = 150 -- 真实玩家最小血量上限（满血大概率 200hp）：槽位 0..3 中 hp_max 低于该值的按非玩家处理（<=0 关闭）
Config.hotkey_every_n_frames = 4     -- 热键批量轮询每 N 帧一次（降频省开销；越大延迟越高）

-- 阶段化档案：>70% benevolent（善意，direction=-1）；<=70% 沿用三阶段恶意：
-- 55%~70% wounded，25%~55% low_hp，<=25% critical
Config.micro_phase_enabled = true
Config.micro_phase_hp_benevolent = 0.70  -- 血量比例 > 该值进入 benevolent（善意）
Config.micro_phase_hp_wounded = 0.70     -- 血量比例 <= 该值且 > low_hp 进入 wounded
Config.micro_phase_hp_low_hp = 0.55      -- 怪物血量比例 <= 该值进入 low_hp
Config.micro_phase_hp_critical = 0.25    -- 怪物血量比例 <= 该值进入 critical
Config.micro_strength_min_scale = 0.55    -- 样本少时 strength 的最低缩放
Config.micro_max_pick_prob = 0.49         -- 单个 B 的最高选取概率上限
Config.micro_phase_profile = {
    normal = {            -- 血量读不到/阶段关闭时的回退（保守恶意默认）
        orientation = 1.0,
        self_weight = 1.0,    -- 正常怕掉血
        burst_bonus = 1.0,
        strength = 1.5,
        exploration = 0.4,
    },
    benevolent = {        -- 血量 > 70%：善意方向，回避玩家损失与怪物自损
        direction = -1.0,     -- 善意方向（<0 触发善良评分；orientation 的别名）
        strength = 3.0,       -- 参考 4.0 保守取 3.0，避免分布过度集中
        prior_samples = 2.0,  -- 阶段先验样本覆盖（比全局 5 更快响应实战）
        exploration = 0.22,   -- 保持全局探索硬下限，避免固化
        zero_hp_bonus = 1.0,  -- 善良评分维度：零掉血窗口率权重
        low_damage_bonus = 0.6, -- 善良评分维度：低伤害率权重
        miss_bonus = 0.8,     -- 善良评分维度：完全未命中/无接触率权重
        low_burst_bonus = 0.4, -- 善良评分维度：低爆发率权重
        low_maxhit_bonus = 0.4, -- 善良评分维度：低单次最大伤害率权重
        self_weight = 2.0,    -- 怪物自损在方向外独立惩罚，善意模式同样怕自己掉血
        burst_bonus = 2.0,
        damage_weight = 2.0,  -- 放大回避玩家平均掉血
        aoe_weight = 2.5,     -- 放大回避单次大伤害 max_hit
        hit_weight = 2.0,     -- 命中率项：玩家被命中的代理，善意下权重越低越好（无玩家动作读取，见切退化为无伤/低命中）
        deflect_weight = 2.0, -- 无伤窗口率（samples-hits）代理被见切/无敌帧：善意方向下越高权重越大
    },
    wounded = {           -- 血量 55% ~ 70%
        orientation = 1.25,
        self_weight = 0.5,    -- 允许换血
        burst_bonus = 1.4,
        strength = 2.0,
        exploration = 0.3,
    },
    low_hp = {            -- 血量 25% ~ 55%
        orientation = 1.6,
        self_weight = 0.8,
        burst_bonus = 1.6,
        strength = 2.5,
        exploration = 0.2,
    },
    critical = {          -- 血量 <= 25%
        orientation = 1.6,
        self_weight = 1.0,
        burst_bonus = 1.6,
        strength = 3.0,
        exploration = 0.22,
    },
}

-- =============================================================================
-- 阶段 B.2：只读寄存器探测（默认关闭，不改权重、不学习）
-- =============================================================================
Config.register_probe_enabled = false -- 是否启用只读寄存器探测（需要插桩 THK）
Config.perf_log_enabled = false       -- 实机性能计时开关（默认关闭；需要测性能时再手动开启，关闭时无 PerfNow/分段开销）
Config.perf_log_interval = 600        -- 性能计时输出间隔（帧）
Config.flying_alt_gate_high = 1000    -- 玩家与怪物高度差(y差) > 1000：关闭该怪学习/代理门（含非飞行招式）
Config.flying_alt_gate_low = -800     -- 高度差 < -800：关闭门
Config.flying_alt_gate_open_low = -100 -- 解除门：高度差回到 [-100, 100]
Config.flying_alt_gate_open_high = 100
-- 飞行白名单学习怪物白名单（用户已审核，2026-12-26）：只有下列怪物进行飞行白名单学习/灰区判定
Config.flying_monster_whitelist = {
    ["em001"] = true, -- 火龙 Rathalos
    ["em009"] = true, -- 雌火龙 Rathian
    ["em010"] = true, -- 樱火龙 Pink Rathian
    ["em011"] = true, -- 苍火龙 Azure Rathalos
    ["em016"] = true, -- 钢龙 Kushala Daora
    ["em017"] = true, -- 炎妃龙 Lunastra
    ["em018"] = true, -- 炎王龙 Teostra
    ["em026"] = true, -- 冥灯龙 Xeno'jiiva
    ["em031"] = true, -- 浮空龙 Paolumu
    ["em032"] = true, -- 风漂龙 Legiana
    ["em039"] = true, -- 爆鳞龙 Bazelgeuse
    ["em072"] = true, -- 浮眠龙 Nightshade Paolumu
    ["em073"] = true, -- 霜翼风漂龙 Shrieking Legiana
    ["em076"] = true, -- 红莲爆鳞龙 Seething Bazelgeuse
    ["em079"] = true, -- 冰呪龙 Velkhana
    ["em080"] = true, -- 溟波龙 Namielle
    ["em087"] = true, -- 煌黑龙 Alatreon（in-game id 87；解包 em050_00）
    ["em088"] = true, -- 金火龙 Gold Rathian
    ["em089"] = true, -- 银火龙 Silver Rathalos
    ["em090"] = true, -- 黑狼鸟 Yian Garuga
    ["em097"] = true, -- 冥赤龙 Safi'jiiva
    ["em099"] = true, -- 战痕黑狼鸟 Scarred Yian Garuga
    ["em101"] = true, -- 黑龙 Fatalis
}
-- 非战斗 Boss/小怪/环境物白名单（Monsters(zako)）：不加载钩子数据、不参与 AI（C++ 同名单同步过滤）
Config.non_combat_monster_whitelist = {
    ["em002"] = true, -- 草食龙
    ["em003"] = true, -- 贼龙
    ["em005"] = true, -- 香菇猪
    ["em006"] = true, -- 咬鱼
    ["em008"] = true, -- 冠突龙♂
    ["em040"] = true, -- 甲壳草食龙
    ["em041"] = true, -- 精灵鹿M
    ["em042"] = true, -- 精灵鹿F
    ["em043"] = true, -- 巨甲虫
    ["em044"] = true, -- 巨峰
    ["em045"] = true, -- 行翼龙
    ["em046"] = true, -- 冠突龙♀
    ["em047"] = true, -- 芳翼龙
    ["em048"] = true, -- 猫蜥龙
    ["em049"] = true, -- 酸翼龙
    ["em050"] = true, -- 痹贼龙
    ["em052"] = true, -- 突击龙
    ["em053"] = true, -- 响翼龙
    ["em054"] = true, -- 散热器官1
    ["em055"] = true, -- 副散热器官2
    ["em056"] = true, -- 奇面族
    ["em057"] = true, -- 小木桶
    ["em058"] = true, -- 大木桶
    ["em059"] = true, -- 木桩
    ["em082"] = true, -- 波波
    ["em083"] = true, -- 雪鹿
    ["em084"] = true, -- 冰豺狼
    ["em085"] = true, -- 冬翼龙
    ["em086"] = true, -- 兽缠族
    ["em098"] = true, -- 训练小车
}
Config.register_manifest = "data/register_manifest.lua" -- 寄存器事件清单路径
Config.register_slots = { 14, 15, 16, 17, 18, 19 } -- 6 个物理寄存器槽位（表码3+选项2+计数器）

-- 阶段 B.3：寄存器事件窗口学习（默认关闭；先确认 B.2 能稳定打印 [PROBE] 事件再开）
-- 按 counter 变化切分窗口，累计玩家/怪物 HP 负增量并追加写入 JSONL journal；
-- 不写 THK、不写游戏内存；离线用 tools/thk_learn.py 重算权重生成下一场 THK。
Config.register_learning_enabled = false
Config.register_events_path = "MHW-AILearn/data/register_events.jsonl"
Config.register_window_timeout = 12.0 -- 单个事件窗口最长时间（秒），超时结算并关闭

-- 安全管理：以下任一条件成立立即放弃代理，不写内存
Config.safe_guard = {
    require_monster_alive = true,     -- 怪物血量可读且未死亡
    min_hp_ratio = 0.05,              -- 怪物血量比例低于该值不再发起代理（0.05=5%；<=0 关闭）
    require_player_alive = true,      -- 玩家血量可读且未死亡
    require_in_quest = true,         -- 必须处于任务地图且不是据点
    require_player_near = true,      -- 距离不超过 max_intercept_distance
    forbid_when_monster_trapped = false, -- 怪物被陷阱代理时是否禁止代理
}

-- =============================================================================
-- 6. 数据持久化（Store）
-- =============================================================================
Config.data_dir = "MHW-AILearn/data" -- 数据根目录（连招、单招池、各学习池都在其下）
Config.persist_to_disk = true        -- 启用磁盘持久化：Delete/Home/模式切换/超过7000距离时保存
Config.backup_count = 1              -- 保留的历史备份份数
Config.export_json = false           -- 是否额外导出 lab.json 供外部分析
Config.single_target_damage = true   -- 玩家掉血只归因给最近的一只怪（多怪场景）

-- =============================================================================
-- 7. 日志
-- =============================================================================
Config.log_level = 2                -- 日志级别：0=静默 1=错误 2=信息 3=调试
Config.log_rate_limit = 0.5         -- 同一日志 key 的最小输出间隔（秒）
Config.print_enabled = true          -- 诊断打印总开关
Config.loader_config_path = "loader-config.json" -- 配置重载时同步 loader 日志配置

-- =============================================================================
-- 8. 合法/危险动作池（按怪物 ID）
-- =============================================================================
-- RiskActionPool: 明确不参与“安全池”的动作（多为远程/大范围粪招）
Config.RiskActionPool = {
    em013_00 = { 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 168, 169, 170, 171, 172, 173, 174, 175, 176, 177, 178, 179 }, -- 黑龙：远程/大范围
    em023_05 = { 195, 196 },          -- 该怪物的高风险动作
    em104_00 = { 181, 182 },          -- 该怪物的高风险动作
    em124_00 = { 15, 16, 20 },        -- 该怪物的高风险动作
    DEFAULT  = { 0 },                 -- 未列出的怪物默认排除 0
}

-- 明确禁止回放的动作（会让怪物卡死/无敌帧/演出）
Config.ForbiddenFSM = {
    [0] = true, [1] = true, [2] = true, [3] = true, [7] = true, [9] = true, [10] = true,
    [11] = true, [15] = true, [17] = true, [20] = true, [23] = true,
    [18] = true, [36] = true, [37] = true, [50] = true,
    -- 非战斗/特殊 THK 状态；与 ForbiddenTHK 同步（ForbiddenFSM 额外禁止 0 待机）
    -- 不包含 55（Global 为战斗代理主入口）
}

-- 单招 A 底层过滤：A 为这些 THK 状态时不代理 A->B（优先级高于过渡动作池）
-- 没有 [0]（Combat_Main 正常战斗主状态）；其余 THK 作用域：
--   1 Combat_Enter / 2 Search / 3 Discover / 7 Rage_Enter / 9 Exhaust_Enter / 10 Exhaust_End
--   11 Mount / 15 Non_Combat_Main / 17 Combat_Area_Change / 18 Non_Combat_Hit
--   20 Combat_Critical_HP / 23 Combat_Turf_War_A / 36 Combat_Blinded / 37 Combat_Blinded_Recovery
--   50 Combat_Turf_War_B
-- 不排除 [0] Combat_Main（正常战斗）与 [55] Global（战斗代理主入口）
Config.ForbiddenTHK = {
    [1] = true, [2] = true, [3] = true, [7] = true, [9] = true, [10] = true, [11] = true,
    [15] = true, [17] = true, [18] = true, [20] = true, [23] = true,
    [36] = true, [37] = true, [50] = true,
}

-- 据点地图（用于安全判定，据点内禁止代理）
Config.town_maps = { [301] = true, [302] = true, [305] = true, [306] = true }
-- 换图自动化（F5 热开关：运行时切换，不写盘）
-- 营地/非营地统一按 4 张 town_maps 白名单地图判断，营地切换即地图切换：
-- 营地（白名单内）：固有机制 = 热重载配置（保留 F5 状态）+ 关闭学习 + 清空内存；
--   F5 连携：回营地前学习仍开启（有未保存数据）时先自动保存（flushAll + saveAll）再清空；F5 关闭则不保存。
-- 非营地（白名单外）：保留内存；F5 开启时自动开启学习，并延迟 map_auto_delete_delay 秒自动 Del 进入代理
--   （到点仅当前地图怪物已有学习数据才代理，未学习不代理）；F5 关闭时不自动开启学习/代理。
Config.auto_proxy_learning = true    -- 默认开启
Config.map_auto_delete_delay = 2.0   -- 非营地换图（F5 开启）后延迟多少秒自动执行 Del 进入代理
-- town_silent_delay 已移除（营地静默机制已删除）
Config.auto_iter_delay = 3.0         -- 代理怪物死亡时延迟多少秒自动执行 Del（迭代学习）
-- auto_iter_death_count 已移除（全队累计死亡 3 次规则移除）；保留字段兼容旧配置
Config.auto_iter_death_count = 0

return Config
