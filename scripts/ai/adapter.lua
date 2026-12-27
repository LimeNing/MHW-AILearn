-- ai/adapter.lua
-- =============================================================================
-- 游戏适配层：唯一直接接触 旧引擎 API 的文件
--
-- 职责：
--   1. 把 MHW_AILearn.Player / MHW_AILearn.World / 怪物内存 读成纯数据快照
--   2. 计算「玩家掉血 / 怪物掉血」增量（按最近目标归因）
--   3. 提供写入怪物 FSM 的唯一入口（含禁用招拦截）
--   4. 所有 API 调用都做存在性判断与 pcall，缺 API 时静默降级
-- =============================================================================

local Adapter = {}
Adapter.__index = Adapter

-- 旧引擎 1.3.2 标准地址（deps/ghidra_export.h:38 / :?）
-- PlayerBasePlot 是模块内全局变量；MHW_AILearn_GetAddress 会对模块内地址先自动解引用一次，
-- 所以标准写法就是 MHW_AILearn_GetAddress(0x1450139A0, {0x50})，与源码
-- GetPlot(*(undefined**)PlayerBasePlot, {0x50}) 完全等价。
local PLAYER_BASE = 0x1450139A0
local WORLD_BASE = 0x1451C4E68

-- 多人队伍：sPlayer 槽位数组（0x740 步长），玩家 HP 仍在 +0x7630
local PARTY_BASE = 0x14500ECA0
local PARTY_SLOT_OFFSET = 0x50
local PARTY_STRIDE = 0x740
local PARTY_SLOTS = 0x18
local PARTY_PLAYER_OFFSET = 0x8
local PARTY_HP_OFFSET = 0x7630
local PLAYER_SLOT_COUNT = 4 -- 真实玩家槽位 0..3：其余槽位为随从猫等非玩家类型，不计入队友统计

local function apiReady()
    return type(MHW_AILearn_GetAddressData) == "function" and type(MHW_AILearn_GetAddress) == "function"
end

-- 定制 DLL 热路径接口探测：原版 旧引擎 没有这些函数时自动回退旧 API
local HAS = {
    monsterSnapshot = type(MHW_AILearn_GetMonsterSnapshot) == "function",
    playerSnapshot = type(MHW_AILearn_GetPlayerSnapshot) == "function",
    frameSnapshot = type(MHW_AILearn_GetFrameSnapshot) == "function",
    setMonsterFsm = type(MHW_AILearn_SetMonsterFsm) == "function",
    readIntFast = type(MHW_AILearn_ReadIntFast) == "function",
    readFloatFast = type(MHW_AILearn_ReadFloatFast) == "function",
    addressFast1 = type(MHW_AILearn_GetAddressFast1) == "function",
    getAddressData = type(MHW_AILearn_GetAddressData) == "function",
    getAddress = type(MHW_AILearn_GetAddress) == "function",
    setAddressData = type(MHW_AILearn_SetAddressData) == "function",
    allMonster = type(MHW_AILearn_GetAllMonster) == "function",
    party = type(MHW_AILearn_ReadParty) == "function",
}

-- 热点路径缓存 C 接口为局部变量（避免每次内存读取都做 Lua 全局表查找）
local fastReadInt = HAS.readIntFast and MHW_AILearn_ReadIntFast or nil
local fastReadFloat = HAS.readFloatFast and MHW_AILearn_ReadFloatFast or nil
local fastGetAddressData = HAS.getAddressData and MHW_AILearn_GetAddressData or nil
local fastGetAddress = HAS.getAddress and MHW_AILearn_GetAddress or nil
local fastAddressFast1 = HAS.addressFast1 and MHW_AILearn_GetAddressFast1 or nil
local fastFrameSnapshot = HAS.frameSnapshot and MHW_AILearn_GetFrameSnapshot or nil
local fastPlayerSnapshot = HAS.playerSnapshot and MHW_AILearn_GetPlayerSnapshot or nil
local fastMonsterSnapshot = HAS.monsterSnapshot and MHW_AILearn_GetMonsterSnapshot or nil
local fastAllMonster = HAS.allMonster and MHW_AILearn_GetAllMonster or nil
local fastSetMonsterFsm = HAS.setMonsterFsm and MHW_AILearn_SetMonsterFsm or nil
local fastParty = HAS.party and MHW_AILearn_ReadParty or nil

-- 返回 value, ok；ok=false 表示这次读取失败（区别于读到合法的 0）
local function read(addr, kind)
    if type(addr) ~= "number" or addr < 0x10000 then return 0, false end
    if kind == "int" and fastReadInt then
        local v = fastReadInt(addr)
        if type(v) == "number" then return v, true end
    elseif kind == "float" and fastReadFloat then
        local v = fastReadFloat(addr)
        if type(v) == "number" then return v, true end
    end
    if not fastGetAddressData then return 0, false end
    local v = fastGetAddressData(addr, kind)
    if v == nil or v == false or type(v) ~= "number" then return 0, false end
    return v, true
end

local function readPtr(base, offset)
    if type(base) ~= "number" or base <= 0 then return 0 end
    if fastAddressFast1 then
        local v = fastAddressFast1(base, offset)
        if type(v) == "number" then return v end
    end
    if not fastGetAddress then return 0 end
    local v = fastGetAddress(base, { offset })
    if type(v) ~= "number" then return 0 end
    return v
end

-- 手动读取 8 字节指针（旧引擎 没有直接读指针的 API，用两个 int32 拼）
local U32 = 4294967296
local function readU32(addr)
    local v, ok = read(addr, "int")
    if not ok then return nil end
    if v < 0 then v = v + U32 end
    return v
end

local function readPtr64(addr)
    local lo = readU32(addr)
    local hi = readU32(addr + 4)
    if lo == nil or hi == nil then return 0 end
    return hi * U32 + lo
end

-- 每帧一次 C++ 快照：玩家 + 当前关心的怪物，后续 read* 直接复用
function Adapter:prepareFrame(snaps)
    if not fastFrameSnapshot then return end
    local id = self.clock and self.clock.frame or 0
    if self.fast_frame_id == id then return end
    self.fast_frame_id = id
    self.fast_frame = nil

    local ptrs = self.frame_ptrs
    if not ptrs then
        ptrs = {}
        self.frame_ptrs = ptrs
    end
    -- 怪物指针列表在两次采样之间不变：只在快照表变化时重建，避免每帧清空/重填
    if self._prep_snaps ~= snaps then
        self._prep_snaps = snaps
        for i = #ptrs, 1, -1 do ptrs[i] = nil end
        for _, snap in ipairs(snaps or {}) do
            if type(snap.ptr) == "number" and snap.ptr >= 0x10000 then
                ptrs[#ptrs + 1] = snap.ptr
            end
        end
    end

    local data = fastFrameSnapshot(ptrs)
    if type(data) ~= "table" then return end

    local monsters = self.fast_frame_monsters
    if not monsters then
        monsters = {}
        self.fast_frame_monsters = monsters
    end
    -- C++ 快照表按 ptr 复用：只在 ptr 首次出现或表对象变化时写映射，避免每帧清空/重建
    for _, mon in ipairs(data.monsters or {}) do
        if type(mon) == "table" and type(mon.ptr) == "number"
            and monsters[mon.ptr] ~= mon then
            monsters[mon.ptr] = mon
        end
    end
    local ff = self.fast_frame_buf
    if not ff then
        ff = {}
        self.fast_frame_buf = ff
    end
    ff.player = data.player
    ff.monsters = monsters
    self.fast_frame = ff
    local fp = data.player
    self.fast_frame_px = fp and fp.x or 0
    self.fast_frame_pz = fp and fp.z or 0
end

-- 只读飞行追踪帧：读取每只怪的 fsm/坐标与玩家坐标，不更新任何 HP/掉血基准
function Adapter:traceFrame(snaps)
    if HAS.frameSnapshot then
        self:prepareFrame(snaps)
    end
    local fid = self.clock and self.clock.frame or 0
    local ff = (self.fast_frame and self.fast_frame_id == fid) and self.fast_frame or nil

    local player = nil
    if ff and ff.player then
        -- 直接复用 C++ 玩家快照表（FlyingTrace 只读 x/z），避免每 3 帧复制字段
        player = ff.player
    else
        local ptr = self.player_ptr or 0
        if ptr <= 0 then
            if not self.player_base or self.player_base <= 0 then self:resolveBases() end
            if self.player_base and self.player_base > 0 then
                ptr = readPtr(self.player_base, 0x50)
                self.player_ptr = ptr
            end
        end
        if ptr > 0 then
            player = self._trace_player
            if not player then
                player = {}
                self._trace_player = player
            end
            player.x = read(ptr + 0x160, "float")
            player.y = read(ptr + 0x164, "float")
            player.z = read(ptr + 0x168, "float")
        end
    end

    local traceFrame = self._trace_frame
    if not traceFrame then
        traceFrame = { player = nil, monsters = {} }
        self._trace_frame = traceFrame
    end
    local traceMon = self._trace_mon
    if not traceMon then
        traceMon = {}
        self._trace_mon = traceMon
    end
    local monsters = traceFrame.monsters
    local out = 0
    for _, snap in ipairs(snaps or {}) do
        local ptr = snap.ptr
        if type(ptr) == "number" and ptr >= 0x10000 then
            local s = ff and ff.monsters and ff.monsters[ptr] or nil
            local mon = nil
            if s and s.fsm ~= nil then
                -- 直接复用 C++ 怪物快照表：FlyingTrace 只需要 ptr/mon_id/fsm/坐标/dead
                s.mon_id = snap.mon_id or ""
                mon = s
            else
                local fsm, fsmOk = read(ptr + 0x6278, "int")
                if fsmOk then
                    mon = traceMon[ptr]
                    if not mon then
                        mon = {}
                        traceMon[ptr] = mon
                    end
                    mon.ptr = ptr
                    mon.mon_id = snap.mon_id or ""
                    mon.fsm = fsm
                    mon.x = read(ptr + 0x160, "float")
                    mon.y = read(ptr + 0x164, "float")
                    mon.z = read(ptr + 0x168, "float")
                    mon.frame = 0
                    mon.frame_end = 0
                    mon.progress = 0
                    mon.dead = false
                end
            end
            if mon then
                out = out + 1
                monsters[out] = mon
            end
        end
    end
    for i = out + 1, #monsters do monsters[i] = nil end
    traceFrame.player = player
    return traceFrame
end

function Adapter.new(core, config, log, clock)
    local self = setmetatable({}, Adapter)
    self.core = core
    self.config = config
    self.log = log
    self.clock = clock
    self.engine = nil
    self.ready = false
    self.aob_player = nil
    self.aob_world = nil
    self.player_base = nil
    self.player_ptr = 0
    self.hp_ptr = 0
    self.id_cache = {}       -- ptr -> { id, sub }
    self.dir_debug = {}      -- ptr -> 已打印一次方向原始值
    self.last_player_hp = nil
    self.last_mon_hp = {}    -- ptr -> hp
    self.last_party_hp = {}  -- ptr -> hp，多人队伍汇总用
    self.party_heal_until = {} -- ptr -> 回血保持截止时间（回血优先选招）
    self.party_heal_pos = {}   -- ptr -> {x,z} 最近一次回血玩家位置
    self.local_heal_until = 0  -- 本地玩家回血保持截止时间
    self.local_heal_pos = nil  -- 本地玩家最近一次回血位置
    self.party_victims = {} -- 最近一次检测到掉血的队友位置/掉血量（用于距离归池）
    self.party_positions = {} -- 在场玩家位置（排除随从猫）：最近玩家距离用
    self.party_loss_seq = 0 -- partyLoss 调用序号（供大招识别只消费一次新样本）
    self.party_actions = {} -- ptr -> {fsm,lmt,react_until}，多人逐人直接受击判定
    self.party_direct_loss = 0 -- 本次 partyLoss 中伴随受击动作切换的直接伤害部分
    self.player_action_changed_at = nil -- 本地玩家最近一次动作变化时刻（命中但无伤判定）
    self.party_action_changed_at = nil  -- 队伍任一玩家最近一次动作变化时刻
    self.exec_last_player_hp = nil -- 高频执行器专用，不与学习采样混用
    self.exec_last_mon_hp = {}
    self.frame_player = nil
    self.fast_frame = nil
    self.fast_frame_id = -1
    self._prep_snaps = nil
    self._monview = {}     -- ptr -> 复用的怪物视图表（避免每帧分配）
    self._trace_mon = {}   -- ptr -> 复用的飞行追踪怪物表
    self._trace_player = nil
    self._trace_frame = nil
    self.map_id = 0
    self.map_checked = 0
    self.player = {
        valid = false, hp = 0, hp_max = 0, hp_valid = false,
        x = 0, y = 0, z = 0, dead = false, p_loss = 0,
    }
    if log and HAS.monsterSnapshot and HAS.playerSnapshot then
        log:info("adapter", "快照接口已启用")
    end
    return self
end

function Adapter:setConfig(config)
    self.config = config
    self._playerMinHpMax = nil -- 配置热重载后重新读取白名单 hp_max 阈值
end

function Adapter:setClock(clock)
    self.clock = clock
end

function Adapter:available()
    local E = _G.MHW_AILearn
    self.engine = E
    return type(E) == "table" and E.Player ~= nil and E.Monster ~= nil
end

-- 严格按 旧引擎 1.3.2 源码：
--   void* PlayerBase = *(void**)PlayerBasePlot;      -- PlayerBasePlot = 0x1450139A0
--   void* PlayerPlot = GetPlot(PlayerBase, {0x50});
-- 这里手动读 8 字节得到 PlayerBase，再走 0x50，偏移量与源码完全一致。
function Adapter:probePlayer(playerBase)
    if type(playerBase) ~= "number" or playerBase <= 0 then return false end
    local playerPtr = readPtr(playerBase, 0x50)
    if playerPtr <= 0 then return false end
    local hpPtr = readPtr(playerPtr, 0x7630)
    if hpPtr <= 0 then return false end
    local max, ok = read(hpPtr + 0x60, "float")
    return ok and max > 0
end

function Adapter:resolveBases()
    self.aob_player = PLAYER_BASE
    self.aob_world = WORLD_BASE

    local base = readPtr64(PLAYER_BASE)
    if self:probePlayer(base) then
        self.player_base = base
        return self.aob_player, self.aob_world
    end

    -- 标准地址暂时无效时，只接受「能读到有效玩家血量」的缓存
    if type(MHW_AILearn_GlobalVariable_int) == "function" then
        local ok, cached = pcall(MHW_AILearn_GlobalVariable_int, "Engine_aob_Player")
        if ok and type(cached) == "number" and cached > 0 and cached ~= PLAYER_BASE then
            local cachedBase = readPtr64(cached)
            if self:probePlayer(cachedBase) then
                self.aob_player = cached
                self.player_base = cachedBase
                return self.aob_player, self.aob_world
            end
        end
    end

    self.player_base = base
    return self.aob_player, self.aob_world
end

-- 在 on_init 调用一次：解析基址
function Adapter:init()
    self.engine = _G.MHW_AILearn
    self.ready = self:available()
    if not self.ready then
        self.log:error("adapter", "未检测到 MHW_AILearn.Player / MHW_AILearn.Monster，AI 将保持待机")
        return false
    end

    local E = self.engine
    if E.Player == nil then
        self.log:error("adapter", "MHW_AILearn.Player 缺失")
        return false
    end

    local aobPlayer, worldBase = self:resolveBases()
    local playerPtr = readPtr(self.player_base, 0x50)
    self.log:info("adapter", "玩家基址表=%.0f 玩家基址=%.0f 玩家指针=%.0f 世界基址=%.0f",
        aobPlayer or 0, self.player_base or 0, playerPtr, worldBase or 0)
    return true
end

function Adapter:now()
    return self.clock:now()
end

function Adapter:tick()
    self.clock:tick()
end

function Adapter:reset()
    self.last_player_hp = nil
    self.last_mon_hp = {}
    self.last_party_hp = {}
    self.party_heal_until = {}
    self.party_heal_pos = {}
    self.local_heal_until = 0
    self.local_heal_pos = nil
    self.party_victims = {}
    self.party_actions = {}
    self.party_positions = {}
    self._probe_at = nil
    self._probe_count = 0
    self.party_direct_loss = 0
    -- 队伍读取热路径缓存（槽位指针定期刷新；临时表复用，降低 GC 压力）
    self.party_slot_ptrs = nil
    self.party_slot_tick = 0
    self.party_slot_base = nil
    self._party_next_hp = nil
    self._party_next_actions = nil
    self._party_seen = nil
    self.exec_last_player_hp = nil
    self.exec_last_mon_hp = {}
    self.last_player_action_ok = nil
    self.last_player_fsm = nil
    self.last_player_lmt = nil
    self.player_action_frame = nil
    self.player_react_until = nil
    self.player_action_changed_at = nil
    self.party_action_changed_at = nil
    self.frame_player = nil
    self._prep_snaps = nil
    self.fast_frame = nil
    self.fast_frame_monsters = nil
    self.fast_frame_id = -1
    self._monview = {}     -- ptr -> 复用的怪物视图表
    self._trace_mon = {}   -- ptr -> 复用的飞行追踪怪物表
    self._trace_player = nil
    self._trace_frame = nil
    self.id_cache = {}
    self.last_map_id = nil
    self.rebase_tries = 0
    self.last_rebase = nil
end

-- -----------------------------------------------------------------------------
-- 读取：玩家
-- -----------------------------------------------------------------------------

function Adapter:readPlayer()
    local out = self.player
    out.valid = false
    out.p_loss = 0
    out.direct_p_loss = 0
    out.dot_p_loss = 0
    out.hp_valid = false

    if not self.player_base or self.player_base <= 0 then self:resolveBases() end

    local playerPtr = readPtr(self.player_base, 0x50)
    self.player_ptr = playerPtr
    local now = self.clock and self.clock:now() or os.time()
    local actionChanged = playerPtr > 0 and self:playerActionChanged(playerPtr, now) or false
    if playerPtr > 0 then
        out.x = read(playerPtr + 0x160, "float")
        out.y = read(playerPtr + 0x164, "float")
        out.z = read(playerPtr + 0x168, "float")
        out.valid = true

        local hpPtr = readPtr(playerPtr, 0x7630)
        self.hp_ptr = hpPtr
        local hp, hpOk = read(hpPtr + 0x64, "float")
        local max, maxOk = read(hpPtr + 0x60, "float")
        if hpOk and maxOk and max > 0 then
            out.hp = hp
            out.hp_max = max
            out.hp_valid = true
            out.dead = hp <= 0.01
        else
            -- 读不到血量时不要当成死亡，交给 canIntervene 报「不可读」
            out.dead = false
        end
    else
        out.dead = false
    end

    if out.hp_valid and self.last_player_hp then
        local delta = (self.last_player_hp - out.hp) / out.hp_max
        if delta > 0 then
            -- 与每帧路径一致：只有动作变化/受击保持窗口内的掉血算直接伤害，其余（DoT）只进 dot_p_loss
            self:applyDirectPlayerLoss(out, delta, actionChanged, now)
        end
    end
    if out.hp_valid then self.last_player_hp = out.hp end

    -- 静态地址在场景切换时可能暂时读不到；每 5 秒重试一次 probe，最多 12 次
    if not out.hp_valid and (self.rebase_tries or 0) < 12 then
        local now = self.clock and self.clock:now() or os.time()
        if now - (self.last_rebase or 0) > 5 then
            self.last_rebase = now
            self.rebase_tries = (self.rebase_tries or 0) + 1
            self:resolveBases()
        end
    end

    return out
end

-- 执行器高频读取：只更新自己的基准，不影响 4Hz 学习采样的 last_player_hp
-- 读取本地玩家动作状态（fsm/lmt），判断是否相对上一帧发生了变化
function Adapter:playerActionChanged(ptr, now, snap)
    if type(ptr) ~= "number" or ptr <= 0 then return false end
    local fid = self.clock and self.clock.frame
    if fid ~= nil and self.player_action_frame == fid then return false end
    local fsm, lmt
    if type(snap) == "table" and snap.action_valid == true then
        -- C++ 玩家快照已读取 fsm/lmt，直接复用，省去每帧额外的 C 调用
        fsm = snap.fsm
        local rawLmt = snap.lmt
        lmt = type(rawLmt) == "number" and rawLmt or (tonumber(rawLmt) or 0)
    else
        fsm = read(ptr + 0x6278, "int")
        local lmtPtr = readPtr(ptr, 0x468)
        lmt = 0
        if type(lmtPtr) == "number" and lmtPtr > 0 then
            local lmtValue = read(lmtPtr + 0xE9C4, "int")
            lmt = type(lmtValue) == "number" and lmtValue or (tonumber(lmtValue) or 0)
        end
    end
    if fid ~= nil then self.player_action_frame = fid end
    local changed = self.last_player_action_ok == true
        and (self.last_player_fsm ~= fsm or self.last_player_lmt ~= lmt)
    self.last_player_fsm = fsm
    self.last_player_lmt = lmt
    self.last_player_action_ok = true
    if changed then self.player_action_changed_at = now end
    return changed
end

-- 本地玩家掉血处理：只有伴随受击/代理动作切入（或仍在受击保持窗口内）的掉血才算直接伤害
-- DoT（中毒/异常等）通常不改变玩家动作状态，因此不会进入 direct_p_loss
function Adapter:applyDirectPlayerLoss(out, delta, actionChanged, now)
    if not delta or delta <= 0 then return end
    out.p_loss = self.core.clamp(delta, 0, 1)
    if actionChanged then
        self.player_react_until = now + (self.config.micro_hit_react_hold or 1.0)
    end
    if actionChanged or (self.player_react_until and now <= self.player_react_until) then
        out.direct_p_loss = out.p_loss
    end
    local dot = out.p_loss - (out.direct_p_loss or 0)
    out.dot_p_loss = dot > 0 and dot or 0
end

-- 本地玩家回血检测：HP 比上次增加视为正在回血（保持 micro_heal_hold 秒）
function Adapter:noteLocalHeal(prevHp, curHp, hpMax, now, pos)
    if not (prevHp and curHp and hpMax and hpMax > 0) then return end
    if prevHp <= 0 or curHp <= prevHp then return end
    local delta = (curHp - prevHp) / hpMax
    if delta <= 1e-4 then return end
    self.local_heal_until = now + (self.config.micro_heal_hold or 2.0)
    if type(pos) == "table" then
        self.local_heal_pos = { x = tonumber(pos.x) or 0, z = tonumber(pos.z) or 0 }
    end
end

function Adapter:readPlayerFrame()
    local fid = self.clock and self.clock.frame or 0
    local ff = self.fast_frame
    if ff and self.fast_frame_id == fid and ff.player then
        -- 直接复用 C++ 每帧复用的玩家快照表，避免每帧逐字段拷贝
        local snap = ff.player
        self.frame_player = snap
        snap.valid = true
        snap.p_loss = 0
        snap.direct_p_loss = 0
        snap.dot_p_loss = 0
        local now = self.clock and self.clock:now() or 0
        self.hp_ptr = snap.hp_ptr or 0
        self.player_ptr = snap.ptr or self.player_ptr
        local actionChanged = self:playerActionChanged(self.player_ptr, now, snap)
        if snap.hp_valid and snap.hp_max > 0 then
            if self.exec_last_player_hp then
                local delta = (self.exec_last_player_hp - snap.hp) / snap.hp_max
                if delta > 0 then
                    self:applyDirectPlayerLoss(snap, delta, actionChanged, now)
                elseif delta < 0 then
                    self:noteLocalHeal(self.exec_last_player_hp, snap.hp, snap.hp_max, now, snap)
                end
            end
            self.exec_last_player_hp = snap.hp
        else
            snap.dead = false
        end
        return snap
    end

    local out = self.frame_player
    if not out then
        out = {
            valid = false, hp = 0, hp_max = 0, hp_valid = false,
            x = 0, y = 0, z = 0, dead = false, p_loss = 0, direct_p_loss = 0, dot_p_loss = 0,
        }
        self.frame_player = out
    end
    out.valid = false
    out.hp_valid = false
    out.p_loss = 0
    out.direct_p_loss = 0
    out.dot_p_loss = 0
    local now = self.clock and self.clock:now() or 0
    local actionChanged = false

    if not self.player_base or self.player_base <= 0 then self:resolveBases() end
    local playerPtr = readPtr(self.player_base, 0x50)
    self.player_ptr = playerPtr
    if playerPtr > 0 then
        local playerSnap = fastPlayerSnapshot and fastPlayerSnapshot(playerPtr) or nil
        if type(playerSnap) ~= "table" then playerSnap = nil end
        -- 先取快照，动作变化判定可直接复用快照中的 fsm/lmt
        actionChanged = self:playerActionChanged(playerPtr, now, playerSnap)
        if playerSnap then
            local snap = playerSnap
            do
                out.x = snap.x or 0
                out.y = snap.y or 0
                out.z = snap.z or 0
                out.hp = snap.hp or 0
                out.hp_max = snap.hp_max or 0
                out.hp_valid = snap.hp_valid == true
                out.dead = snap.dead == true
                self.hp_ptr = snap.hp_ptr or 0
                out.valid = true
                if out.hp_valid and out.hp_max > 0 then
                    if self.exec_last_player_hp then
                        local delta = (self.exec_last_player_hp - out.hp) / out.hp_max
                        if delta > 0 then
                            self:applyDirectPlayerLoss(out, delta, actionChanged, now)
                        elseif delta < 0 then
                            self:noteLocalHeal(self.exec_last_player_hp, out.hp, out.hp_max, now, out)
                        end
                    end
                    self.exec_last_player_hp = out.hp
                else
                    out.dead = false
                end
                return out
            end
        end

        out.x = read(playerPtr + 0x160, "float")
        out.y = read(playerPtr + 0x164, "float")
        out.z = read(playerPtr + 0x168, "float")
        out.valid = true

        local hpPtr = readPtr(playerPtr, 0x7630)
        self.hp_ptr = hpPtr
        local hp, hpOk = read(hpPtr + 0x64, "float")
        local max, maxOk = read(hpPtr + 0x60, "float")
        if hpOk and maxOk and max > 0 then
            out.hp = hp
            out.hp_max = max
            out.hp_valid = true
            out.dead = hp <= 0.01
            if self.exec_last_player_hp then
                local delta = (self.exec_last_player_hp - hp) / max
                if delta > 0 then
                    self:applyDirectPlayerLoss(out, delta, actionChanged, now)
                elseif delta < 0 then
                    self:noteLocalHeal(self.exec_last_player_hp, hp, max, now, out)
                end
            end
            self.exec_last_player_hp = hp
        else
            out.dead = false
        end
    else
        out.dead = false
    end
    return out
end

-- 多人队伍掉血汇总：按每个玩家自己的最大 HP 归一化后累加
-- 读不到队伍数组时返回 nil，调用方回退本地玩家 p_loss
-- 队伍基址缓存：每 30 次调用刷新一次（与槽位刷新同节拍）；无效时每次重读，便于尽快发现新队伍
function Adapter:_partyBase(tick)
    local base = self.party_base
    if base and base > 0 and (tick % 30) ~= 1 then return base end
    base = readPtr64(PARTY_BASE)
    if not base or base <= 0 then
        self.party_base = nil
        return 0
    end
    self.party_base = base
    return base
end

function Adapter:partyLoss()
    self.party_direct_loss = 0
    -- 每次读取先清空在场玩家位置表：无队伍数据/关闭统计时不会残留旧坐标
    local positions = self.party_positions
    if not positions then positions = {}; self.party_positions = positions end
    for i = #positions, 1, -1 do positions[i] = nil end
    if self.config.party_hp_enabled == false then return nil end
    -- 批量 C++ 读取队伍槽位（一次调用返回所有有效槽位的 ptr/hp/hp_max/fsm/lmt/x/z）
    if not fastParty then return nil end
    local party = fastParty()
    if type(party) ~= "table" or #party == 0 then
        if type(party) ~= "table" and not self.party_logged then
            self.party_logged = true
            self.log:info("party", "多人队伍生命值基址无效，连招回退本地玩家")
        end
        return nil
    end
    -- 复用临时表，避免每帧分配/回收 4~6 张表
    local next_hp = self._party_next_hp
    if not next_hp then next_hp = {}; self._party_next_hp = next_hp end
    local next_actions = self._party_next_actions
    if not next_actions then next_actions = {}; self._party_next_actions = next_actions end
    local seen = self._party_seen
    if not seen then seen = {}; self._party_seen = seen end
    for k in pairs(next_hp) do next_hp[k] = nil end
    for k in pairs(next_actions) do next_actions[k] = nil end
    for k in pairs(seen) do seen[k] = nil end
    local victims = self.party_victims
    if not victims then victims = {}; self.party_victims = victims end
    for i = #victims, 1, -1 do victims[i] = nil end

    local prevHpMap = self.last_party_hp
    local prevActions = self.party_actions
    local healUntil = self.party_heal_until
    local healPos = self.party_heal_pos
    local loss, directLoss, count = 0, 0, 0
    local pn = 0
    local now = self.clock and self.clock:now() or 0
    local cfg = self.config
    local hold = cfg.micro_hit_react_hold or 1.0
    local healHold = cfg.micro_heal_hold or 2.0
    for a = 1, #party do
        local item = party[a]
        local ptr = item.ptr
        if ptr and ptr >= 0x10000 and not seen[ptr] then
            seen[ptr] = true
            local max, cur = item.hp_max, item.hp
            local hpOk = item.hp_valid == true
                and max > 1 and max < 10000 and cur >= 0 and cur <= max * 1.2
            if hpOk and self:isPlayerSlot(item) then
                local fsm = item.fsm
                if type(fsm) ~= "number" then fsm = 0 end
                local lmt = item.lmt
                if type(lmt) ~= "number" then lmt = 0 end
                local act = prevActions[ptr]
                local changed = act and (act.fsm ~= fsm or act.lmt ~= lmt)
                if changed then self.party_action_changed_at = now end
                if not act then
                    act = { fsm = fsm, lmt = lmt, react_until = 0 }
                else
                    act.fsm = fsm
                    act.lmt = lmt
                end
                next_actions[ptr] = act
                local prev = prevHpMap[ptr]
                local vx, vz = item.x, item.z
                local hasPos = vx ~= nil and vz ~= nil
                if prev and cur < prev then
                    local d = (prev - cur) / max
                    loss = loss + d
                    if changed then
                        act.react_until = now + hold
                    end
                    local isDirect = changed or (act.react_until and now <= act.react_until)
                    if isDirect then directLoss = directLoss + d end
                    if hasPos then
                        local v = victims[#victims + 1]
                        if not v then
                            v = {}
                            victims[#victims + 1] = v
                        end
                        v.ptr = ptr
                        v.loss = d
                        v.direct = isDirect and d or 0
                        v.x = vx
                        v.z = vz
                    end
                end
                -- 回血检测：HP 比上次增加视为正在回血（保持 micro_heal_hold 秒）
                if prev and prev > 0 and cur > prev then
                    local heal = (cur - prev) / max
                    if heal > 1e-4 then
                        healUntil[ptr] = now + healHold
                    end
                end
                local healAt = healUntil[ptr]
                if healAt and healAt >= now and hasPos then
                    local pos = healPos[ptr]
                    if not pos then
                        pos = {}
                        healPos[ptr] = pos
                    end
                    pos.x = vx
                    pos.z = vz
                end
                if hasPos then
                    pn = pn + 1
                    local pos = positions[pn]
                    if not pos then
                        pos = {}
                        positions[pn] = pos
                    end
                    pos.x = vx
                    pos.z = vz
                end
                next_hp[ptr] = cur
                count = count + 1
            end
        end
    end
    for i = pn + 1, #positions do positions[i] = nil end

    -- 交换复用表：旧表变为下一轮 scratch，避免分配新表
    self._party_next_hp = prevHpMap
    self._party_next_actions = prevActions
    self.last_party_hp = next_hp
    self.party_actions = next_actions
    self.party_direct_loss = self.core.clamp(directLoss, 0, 1)
    self.party_loss_seq = (self.party_loss_seq or 0) + 1
    if count == 0 then return nil end
    if not self.party_logged then
        self.party_logged = true
        self.log:info("party", "多人队伍生命值已启用：玩家数=%d", count)
    end
    return self.core.clamp(loss, 0, 1)
end

-- 真实玩家槽位白名单：本地玩家按指针直接确定，其余真实玩家按玩家槽位 0..3；
-- 槽位 0..3 之外的槽位（随从猫等）一律不视为玩家。
function Adapter:isPlayerSlot(item)
    if type(item) ~= "table" then return false end
    local ptr = item.ptr
    if type(ptr) ~= "number" or ptr < 0x10000 then return false end
    if self.player_ptr and self.player_ptr > 0 and ptr == self.player_ptr then return true end
    local slot = item.slot
    if type(slot) ~= "number" or slot < 0 or slot >= PLAYER_SLOT_COUNT then return false end
    -- 真实玩家满血大概率 200hp：槽位 0..3 中 hp_max 过小的槽位（如随从猫）不按玩家处理
    local minHpMax = self._playerMinHpMax
    if minHpMax == nil then
        minHpMax = tonumber(self.config and self.config.party_player_min_hp_max) or 150
        self._playerMinHpMax = minHpMax
    end
    local hpMax = tonumber(item.hp_max)
    if minHpMax > 0 and hpMax and hpMax < minHpMax then return false end
    return true
end

-- 非玩家槽位（随从猫等）判定：返回 true 时 partyLoss 不统计该槽位的 HP/位置/动作/回血/受击，
-- 选招的最近玩家距离也不计入该槽位。
function Adapter:isPalicoSlot(item)
    return not self:isPlayerSlot(item)
end

-- 读取连续 32 位整数（探测日志用）：返回逗号分隔字符串
-- 探测日志同时写面板与磁盘（MHW_AILearn_DiagLog → MHW-AILearn.log），便于离线分析
local function probeLog(adapter, key, fmt, ...)
    adapter.log:info(key, fmt, ...)
    if type(MHW_AILearn_DiagLog) == "function" then
        MHW_AILearn_DiagLog(string.format(fmt, ...))
    end
end

local function intWords(base, startOff, count)
    local out = {}
    for i = 0, count - 1 do
        out[i + 1] = tostring(read(base + startOff + i * 4, "int"))
    end
    return table.concat(out, ",")
end

-- 随从猫识别探测（临时诊断，party_probe_max 次后停止）：
-- 低频输出槽位布局摘要 + 每个在场槽位的槽位结构地址/实体指针/候选区域原始 32 位值，
-- 便于联机对比 1~2 人（有随从猫）与 3~4 人（无随从猫）的槽位差异，确定猫的槽位/地址/特征字段。
function Adapter:logPartyProbe(party, now)
    local cfg = self.config
    if cfg.party_probe_enabled == false then return end
    local limit = cfg.party_probe_max or 120
    local count = self._probe_count or 0
    if count >= limit then return end
    local interval = cfg.party_probe_interval or 10.0
    if self._probe_at and now - self._probe_at < interval then return end
    local base = self.party_base
    if not base or base <= 0 then
        base = readPtr64(PARTY_BASE)
        if base and base > 0 then self.party_base = base end
    end
    if not base or base <= 0 then
        self._probe_at = now
        self._probe_count = count + 1
        probeLog(self, "party_probe_base", "[队伍探测] 基址无效（未进任务或队伍数组未就绪）")
        return
    end
    self._probe_at = now
    self._probe_count = count + 1

    local slots = {}
    local players = 0
    for i = 1, #party do
        local item = party[i]
        slots[#slots + 1] = tostring(item.slot)
        if self:isPlayerSlot(item) then players = players + 1 end
    end
    local lp = self.frame_player or self.player or {}
    probeLog(self, "party_probe_layout",
        "[队伍探测] 布局 map=%s slots=[%s] players=%d local=0x%X localpos=(%.0f,%.0f)",
        tostring(self.map_id or 0), table.concat(slots, ","), players,
        self.player_ptr or 0, tonumber(lp.x) or 0, tonumber(lp.z) or 0)

    for i = 1, #party do
        local item = party[i]
        local slotIdx = item.slot
        local sb, slotWords = 0, ""
        if type(slotIdx) == "number" then
            sb = base + PARTY_SLOT_OFFSET + slotIdx * PARTY_STRIDE
            slotWords = intWords(sb, 0, 20)
        end
        local ptr = item.ptr or 0
        local entWords, fsmWords = "", ""
        if ptr >= 0x10000 then
            entWords = intWords(ptr, 0, 16)
            fsmWords = intWords(ptr, 0x6260, 16)
        end
        probeLog(self, "party_probe_" .. tostring(slotIdx),
            "[队伍探测] slot=%s slotBase=0x%X ptr=0x%X local=0x%X player=%s hp=%.0f/%.0f hp_valid=%s fsm=%s lmt=%s pos=(%.0f,%.0f) slot32=[%s] ent32=[%s] fsm32=[%s]",
            tostring(slotIdx), sb, ptr, self.player_ptr or 0, tostring(self:isPlayerSlot(item)),
            item.hp or 0, item.hp_max or 0, tostring(item.hp_valid), tostring(item.fsm), tostring(item.lmt),
            item.x or 0, item.z or 0, slotWords, entWords, fsmWords)
    end

    -- 全部 24 槽原始指针（含未进入 party 表的槽位）
    local allSlots = {}
    for i = 0, PARTY_SLOTS - 1 do
        local p = readPtr64(base + PARTY_SLOT_OFFSET + i * PARTY_STRIDE + PARTY_PLAYER_OFFSET)
        if p and p >= 0x10000 then
            allSlots[#allSlots + 1] = tostring(i) .. ":" .. string.format("0x%X", p)
        end
    end
    probeLog(self, "party_probe_slots", "[队伍探测] 全槽 ptrs=[%s]", table.concat(allSlots, ","))

    -- 玩家基址结构（PlayerBasePlot）前 0xD0 内的指针扫描
    local plot = readPtr64(PLAYER_BASE)
    if plot and plot >= 0x10000 then
        local ptrs = {}
        for off = 0, 0xD0, 8 do
            local v = readPtr64(plot + off)
            if v and v >= 0x10000 then
                ptrs[#ptrs + 1] = string.format("%X:0x%X", off, v)
            end
        end
        probeLog(self, "party_probe_plot", "[队伍探测] 玩家基址 plot=0x%X ptrs=[%s]",
            plot, table.concat(ptrs, ","))
    end

    -- 引擎实体列表（若随从猫在其中可定位）
    local listFn = MHW_AILearn_GetAllMonster
    if type(listFn) == "function" then
        local ok, list = pcall(listFn)
        if ok and type(list) == "table" then
            local items = {}
            for k, v in pairs(list) do
                local p = tonumber(k) or tonumber(v)
                if p and p >= 0x10000 and #items < 16 then
                    local id = read(p + 0x12280, "int")
                    local fsm = read(p + 0x6278, "int")
                    local x = read(p + 0x160, "float")
                    local z = read(p + 0x168, "float")
                    items[#items + 1] = string.format("%X:id=%s/fsm=%s/(%.0f,%.0f)",
                        p, tostring(id), tostring(fsm), tonumber(x) or 0, tonumber(z) or 0)
                end
            end
            probeLog(self, "party_probe_list", "[队伍探测] 实体列表 n=%d [%s]",
                #items, table.concat(items, ","))
        end
    end
end

-- 独立定时探测入口：不依赖 partyLoss/AI 模式（供 Main:tickInner 每 30 帧调用，内部 10 秒节流）
function Adapter:probeTick(now)
    local cfg = self.config
    if not cfg or cfg.party_probe_enabled == false then return end
    if (self._probe_count or 0) >= (cfg.party_probe_max or 120) then return end
    local interval = cfg.party_probe_interval or 10.0
    if self._probe_at and now - self._probe_at < interval then return end
    local party = type(fastParty) == "function" and fastParty() or nil
    self:logPartyProbe(type(party) == "table" and party or {}, now)
end

-- 当前最近玩家距离：取本地玩家与在场玩家槽位（排除随从猫）中离怪物最近者的 2D 距离；
-- 单招选招的距离池优先使用该距离，无可用玩家位置时回退怪物到本地玩家距离。
function Adapter:nearestPlayerDistance(mon)
    if type(mon) ~= "table" then return nil end
    local mx, mz = tonumber(mon.x), tonumber(mon.z)
    if not mx or not mz then return nil end
    local best = nil
    local positions = self.party_positions
    local n = positions and #positions or 0
    for i = 1, n do
        local p = positions[i]
        local dx = mx - p.x
        local dz = mz - p.z
        local d2 = dx * dx + dz * dz
        if not best or d2 < best then best = d2 end
    end
    local lp = self.frame_player or self.player
    if lp and tonumber(lp.x) and tonumber(lp.z) then
        local dx = mx - lp.x
        local dz = mz - lp.z
        local d2 = dx * dx + dz * dz
        if not best or d2 < best then best = d2 end
    end
    if best then return math.sqrt(best) end
    return tonumber(mon.distance)
end

-- 正在回血的玩家位置列表（本地玩家 + 队伍成员，保持 micro_heal_hold 秒）
function Adapter:healingPlayers()
    local now = self.clock and self.clock:now() or 0
    local list = {}
    if (self.local_heal_until or 0) >= now then
        local p = self.frame_player
        if p and p.valid and tonumber(p.x) and tonumber(p.z) then
            list[#list + 1] = { x = tonumber(p.x) or 0, z = tonumber(p.z) or 0, local_player = true }
        elseif self.local_heal_pos then
            list[#list + 1] = { x = self.local_heal_pos.x, z = self.local_heal_pos.z, local_player = true }
        end
    end
    for ptr, untilTime in pairs(self.party_heal_until or {}) do
        if untilTime >= now then
            local pos = self.party_heal_pos and self.party_heal_pos[ptr]
            if pos then
                list[#list + 1] = { x = pos.x, z = pos.z, ptr = ptr }
            end
        end
    end
    return list
end

-- 距离怪物最近的回血玩家水平距离（无回血玩家时返回 nil）
function Adapter:nearestHealerDistance(mon)
    if type(mon) ~= "table" then return nil end
    local mx, mz = tonumber(mon.x), tonumber(mon.z)
    if not mx or not mz then return nil end
    local best = nil
    for _, p in ipairs(self:healingPlayers()) do
        local dx = mx - (tonumber(p.x) or 0)
        local dz = mz - (tonumber(p.z) or 0)
        local d = math.sqrt(dx * dx + dz * dz)
        if not best or d < best then best = d end
    end
    return best
end

-- 执行器高频读取怪物：fsm 每帧读，距离/血量用独立基准，避免影响学习采样
function Adapter:readMonsterFrame(ptr, snapshot, needProgress)
    if type(ptr) ~= "number" or ptr < 0x10000 then return nil end

    local fid = self.clock and self.clock.frame or 0
    local snap
    if self.fast_frame and self.fast_frame_id == fid then
        snap = self.fast_frame.monsters[ptr]
    end
    if not snap and fastMonsterSnapshot then
        local s = fastMonsterSnapshot(ptr)
        if type(s) == "table" then snap = s end
    end

    if snap and snap.fsm ~= nil then
        -- 直接复用 C++ 每帧复用的怪物快照表（按 ptr 缓存，跨帧稳定），不再逐字段拷贝到视图表
        local mon = snap
        mon.mon_id = snapshot and snapshot.mon_id or ""
        mon.p_loss = 0
        mon.m_loss = 0
        mon.player_dead = false
        mon.is_target = false
        -- C++ 快照已按同帧玩家坐标算好 2D 距离；缺失或为 0 时回退 Lua 计算（旧接口/玩家无效）
        local cdist = mon.distance
        if cdist and cdist > 0 then
            mon.distance = cdist
        else
            local px, pz
            if self.fast_frame and self.fast_frame_id == fid then
                px = self.fast_frame_px or 0
                pz = self.fast_frame_pz or 0
            else
                local player = self.frame_player or self.player
                px = player and player.x or 0
                pz = player and player.z or 0
            end
            local dx = (mon.x or 0) - px
            local dz = (mon.z or 0) - pz
            mon.distance = math.sqrt(dx * dx + dz * dz)
        end
        local hpValid = mon.hp_valid == true
        local last = self.exec_last_mon_hp[ptr]
        if hpValid and last and mon.hp_max > 0 then
            local delta = (last - mon.hp) / mon.hp_max
            if delta > 0 then mon.m_loss = self.core.clamp(delta, 0, 1) end
        end
        if hpValid then self.exec_last_mon_hp[ptr] = mon.hp end
        return mon
    end

    -- 慢路径（快照不可用）：复用每只怪的视图表，避免每帧创建临时表造成 GC 压力
    local view = self._monview
    if not view then
        view = {}
        self._monview = view
    end
    local mon = view[ptr]
    if not mon then
        mon = {}
        view[ptr] = mon
    end
    mon.ptr = ptr
    mon.mon_id = snapshot and snapshot.mon_id or ""
    mon.p_loss = 0
    mon.m_loss = 0
    mon.player_dead = false
    mon.is_target = false

    local fsm, fsmOk = read(ptr + 0x6278, "int")
    if not fsmOk then return nil end

    local hpPtr = readPtr(ptr, 0x7670)
    local hp, hpOk = read(hpPtr + 0x64, "float")
    local max, maxOk = read(hpPtr + 0x60, "float")
    local hpValid = hpOk and maxOk and max > 0

    mon.fsm = fsm
    mon.fsm_valid = true
    mon.hp = hp
    mon.hp_max = max
    mon.hp_valid = hpValid
    mon.dead = hpValid and hp <= 0.01 or false
    mon.x = read(ptr + 0x160, "float")
    mon.y = read(ptr + 0x164, "float")
    mon.z = read(ptr + 0x168, "float")
    mon.frame = 0
    mon.frame_end = 0
    mon.progress = 0
    local px, pz
    if self.fast_frame and self.fast_frame_id == fid then
        px = self.fast_frame_px or 0
        pz = self.fast_frame_pz or 0
    else
        local player = self.frame_player or self.player
        px = player and player.x or 0
        pz = player and player.z or 0
    end
    local dx = mon.x - px
    local dz = mon.z - pz
    mon.distance = math.sqrt(dx * dx + dz * dz)

    -- 动作帧进度：monster+0x468 -> frame(+0x10C) / frameEnd(+0x114)
    if needProgress ~= false then
        local actionPtr = readPtr(ptr, 0x468)
        if actionPtr > 0 then
            local frame, frameOk = read(actionPtr + 0x10C, "float")
            local frameEnd, endOk = read(actionPtr + 0x114, "float")
            if frameOk and endOk and frameEnd > 0.001 then
                mon.frame = frame
                mon.frame_end = frameEnd
                mon.progress = self.core.clamp(frame / frameEnd, 0, 1)
            end
        end
    end

    local last = self.exec_last_mon_hp[ptr]
    if hpValid and last then
        local delta = (last - hp) / max
        if delta > 0 then mon.m_loss = self.core.clamp(delta, 0, 1) end
    end
    if hpValid then self.exec_last_mon_hp[ptr] = hp end

    return mon
end

-- 怪物朝向的玩家相对四向：front / back / left / right
-- 分区（从 20° 起顺时针）：front [20,160) 140°，right [160,235) 75°，
-- back [235,305) 70°，left [305,380) 75°
-- 0x170 读不到有效四元数时，尝试 0x1A0，并打印一次原始值用于定位偏移
-- 读取怪物四元数朝向（w,x,y,z,len）：读取失败返回 nil（多返回值，避免热路径建表）
local function readQuatAt(ptr, base)
    local w, wok = read(ptr + base, "float")
    local x, xok = read(ptr + base + 0x4, "float")
    local y, yok = read(ptr + base + 0x8, "float")
    local z, zok = read(ptr + base + 0xC, "float")
    if not (wok and xok and yok and zok) then return nil end
    return w, x, y, z, math.sqrt(w * w + x * x + y * y + z * z)
end

-- 方向原始值诊断日志（仅异常/首次，每怪最多一条；热路径不创建闭包）
local function logDirDebug(adapter, ptr, reason,
    w1, x1, y1, z1, len1, w2, x2, y2, z2, len2)
    local cache = adapter.dir_debug
    if not cache then
        cache = {}
        adapter.dir_debug = cache
    end
    if cache[ptr] then return end
    cache[ptr] = true
    local s1 = "nil"
    if w1 ~= nil then
        s1 = string.format("w=%.3f x=%.3f y=%.3f z=%.3f len=%.3f", w1, x1, y1, z1, len1)
    end
    local s2 = "nil"
    if w2 ~= nil then
        s2 = string.format("w=%.3f x=%.3f y=%.3f z=%.3f len=%.3f", w2, x2, y2, z2, len2)
    end
    adapter.log:info("micro_dir",
        "方向原始值 %s 指针=0x%X | 偏移170 %s | 偏移1A0 %s",
        reason, ptr, s1, s2)
end

-- 方向判定核心：直接接收玩家坐标（hitDirsOf 等热路径不再临时创建 player 表）
function Adapter:directionOfPos(mon, px, pz)
    local cfg = self.config
    if cfg.micro_direction_enabled == false then return nil end
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then return nil end
    local ptr = mon.ptr

    -- 只读实际使用的四元数（0x170 主用；无效时才读 0x1A0 兜底），避免每次 24 次浮点读取
    local rw, rx, ry, rz, rlen = readQuatAt(ptr, 0x170)
    local w, x, y, z, qlen = rw, rx, ry, rz, rlen
    local w2, x2, y2, z2, len2 = nil, nil, nil, nil, nil
    local needFallback = rw == nil or rlen < 0.5 or rlen > 1.5
        or (math.abs(ry) < 0.001 and math.abs(rz) < 0.001)
    if needFallback then
        w2, x2, y2, z2, len2 = readQuatAt(ptr, 0x1A0)
        if w2 ~= nil and len2 > 0.5 and len2 < 1.5 then
            w, x, y, z, qlen = w2, x2, y2, z2, len2
        end
    end

    if w == nil or qlen < 0.001 then
        logDirDebug(self, ptr, "无效四元数", rw, rx, ry, rz, rlen, w2, x2, y2, z2, len2)
        return nil
    end

    -- 标准 Y 轴旋转优先用 y；若 y 接近 0，再用 z 兜底
    local comp, axis = y, "y"
    if math.abs(comp) < 0.001 and math.abs(z) >= 0.001 then
        comp, axis = z, "z"
    end
    local qln = math.sqrt(w * w + comp * comp)
    if qln < 0.001 then
        logDirDebug(self, ptr, "yaw为0 axis=" .. axis, rw, rx, ry, rz, rlen, w2, x2, y2, z2, len2)
        return nil
    end
    -- 实测朝向整体镜像，yaw 补 180°（可在 config 里调整）
    local yaw = 2 * math.atan(comp / qln, w / qln) + (cfg.micro_direction_yaw_offset or 0)

    local dx = (px or 0) - (mon.x or 0)
    local dz = (pz or 0) - (mon.z or 0)
    if math.abs(dx) + math.abs(dz) < 1 then
        logDirDebug(self, ptr, "玩家与怪物坐标重合", rw, rx, ry, rz, rlen, w2, x2, y2, z2, len2)
        return nil
    end

    local rel = math.atan(dx, dz) - yaw
    rel = (rel + math.pi) % (2 * math.pi) - math.pi

    -- 以 20° 为起点顺时针分区：
    -- front [20,160) 140°，right [160,235) 75°，
    -- back [235,305) 70°，left [305,380) 75°
    local deg = rel * 180 / math.pi
    local shifted = (deg - 20) % 360
    if shifted >= 359.999 then shifted = 0 end
    if shifted < 140 then return "front" end
    if shifted >= 190 and shifted < 290 then return "back" end
    if shifted < 190 then return "right" end
    return "left"
end

function Adapter:directionOf(mon, player)
    if self.config.micro_direction_enabled == false then return nil end
    if type(mon) ~= "table" or type(mon.ptr) ~= "number" then return nil end
    if type(player) ~= "table" then return nil end
    return self:directionOfPos(mon, player.x, player.z)
end

-- -----------------------------------------------------------------------------
-- 读取：怪物
-- -----------------------------------------------------------------------------

function Adapter:monsterId(ptr)
    -- 每次都重读：指针可能在同一帧内被新怪物复用，缓存会串数据
    local id, idOk = read(ptr + 0x12280, "int")
    local sub = read(ptr + 0x12288, "int")
    -- 注意：游戏怪物 ID 可以为 0（如蛮颚龙 em100_00 的 ID=0），不能把 0 判为无效
    if not idOk or id < 0 or id > 99999 then return nil end

    local info = { id = id, sub = sub or 0 }
    self.id_cache[ptr] = info
    return info
end

function Adapter:readMonster(ptr, player)
    if type(ptr) ~= "number" or ptr < 0x10000 then return nil end

    local info = self:monsterId(ptr)
    if not info then return nil end

    local hpPtr = readPtr(ptr, 0x7670)
    local hp, hpOk = read(hpPtr + 0x64, "float")
    local hpMax, maxOk = read(hpPtr + 0x60, "float")
    local hpValid = hpOk and maxOk and hpMax > 0
    local fsm, fsmOk = read(ptr + 0x6278, "int")

    local mon = {
        ptr = ptr,
        mon_id = string.format("em%03d_%02d", info.id, info.sub),
        fsm = fsm,
        fsm_valid = fsmOk,
        hp = hp,
        hp_max = hpMax,
        hp_valid = hpValid,
        dead = hpValid and hp <= 0.01 or false,
        x = read(ptr + 0x160, "float"),
        y = read(ptr + 0x164, "float"),
        z = read(ptr + 0x168, "float"),
        distance = 0,
        p_loss = 0,
        m_loss = 0,
        player_dead = false,
        is_target = false,
    }
    mon.distance = self.core.dist2(mon, player)

    local last = self.last_mon_hp[ptr]
    if last and hpValid then
        local delta = (last - hp) / hpMax
        if delta > 0 then mon.m_loss = self.core.clamp(delta, 0, 1) end
    end
    if hpValid then self.last_mon_hp[ptr] = hp end

    return mon
end

-- 被命中玩家方向集合（仅 front/back）：
--   * 队伍受击者（party_victims 中 direct>0）按各自坐标相对怪物方向记录；
--   * 无队伍受击样本时回退本地受伤玩家（p_loss/direct_p_loss>0）；
--   * 同一招前后都命中则 front、back 都为 true；left/right/未知不计。
function Adapter:hitDirsOf(mon, player)
    if type(mon) ~= "table" then return false, false end
    local front, back = false, false
    local victims = self.party_victims
    local counted = false
    if type(victims) == "table" then
        for i = 1, #victims do
            local v = victims[i]
            if v and (v.direct or 0) > 0 and v.x and v.z then
                counted = true
                local dir = self:directionOfPos(mon, v.x, v.z)
                if dir == "front" then front = true
                elseif dir == "back" then back = true end
            end
        end
    end
    if not counted and type(player) == "table"
        and ((tonumber(player.p_loss) or 0) > 0 or (tonumber(player.direct_p_loss) or 0) > 0)
        and player.x and player.z then
        local dir = self:directionOfPos(mon, player.x, player.z)
        if dir == "front" then front = true
        elseif dir == "back" then back = true end
    end
    return front, back
end

-- 非战斗 Boss/小怪/环境物（配置白名单，完整 mon_id 或种类前缀匹配）：不参与 AI 收集
function Adapter:isNonCombatMonster(mon_id)
    local wl = self.config and self.config.non_combat_monster_whitelist
    if type(wl) ~= "table" or type(mon_id) ~= "string" or mon_id == "" then return false end
    if wl[mon_id] == true then return true end
    local kind = mon_id:match("^(em%d+)_") or mon_id
    return wl[kind] == true
end

function Adapter:collect()
    local result = { player = self.player, monsters = {}, map_id = 0 }
    local player = self:readPlayer()
    result.player = player
    result.map_id = self:mapId()
    self.last_collect_stats = { raw = 0, failed = 0, list_type = "none" }

    -- 换图：清掉上一张图的血量基准与 id 缓存，避免跨图串数据
    if self.last_map_id and self.last_map_id ~= result.map_id then
        self.last_mon_hp = {}
        self.id_cache = {}
    end
    self.last_map_id = result.map_id

    if not fastAllMonster then return result end

    local list = fastAllMonster()
    self.last_collect_stats.list_type = type(list)
    if type(list) ~= "table" then return result end

    local monsters = result.monsters
    local seen = {}
    local rawCount, failedCount = 0, 0
    for key, value in pairs(list) do
        local ptr = tonumber(key)
        if not ptr or ptr < 0x10000 then ptr = tonumber(value) end
        if ptr and ptr >= 0x10000 and not seen[ptr] then
            seen[ptr] = true
            rawCount = rawCount + 1
            local mon = self:readMonster(ptr, player)
            if mon and self:isNonCombatMonster(mon.mon_id) then
                mon = nil -- 非战斗白名单：不参与 AI 收集/钩子追踪
            elseif not mon then
                failedCount = failedCount + 1
            end
            if mon then monsters[#monsters + 1] = mon end
        end
    end
    self.last_collect_stats.raw = rawCount
    self.last_collect_stats.failed = failedCount

    -- 清理本帧未出现的指针，避免指针复用后沿用旧 id / 旧血量
    for ptr in pairs(self.id_cache) do
        if not seen[ptr] then self.id_cache[ptr] = nil end
    end
    for ptr in pairs(self.last_mon_hp) do
        if not seen[ptr] then self.last_mon_hp[ptr] = nil end
    end

    -- 伤害归因：优先非死亡怪，再按距离最近；同一份 delta 只给一只
    if self.config.single_target_damage ~= false and #monsters > 0 then
        local target, best = nil, math.huge
        local fallback, fallbackDist = nil, math.huge
        for _, mon in ipairs(monsters) do
            if mon.distance < fallbackDist then
                fallback, fallbackDist = mon, mon.distance
            end
            if not mon.dead and mon.distance < best then
                target, best = mon, mon.distance
            end
        end
        target = target or fallback
        if target then
            target.is_target = true
            -- 单机观察/连招学习只归因直接伤害（排除持续伤害 DoT；多人由 party_p_loss 直接伤害覆盖）
            target.p_loss = tonumber(player.direct_p_loss) or 0
            target.player_dead = player.dead
        end
    else
        for _, mon in ipairs(monsters) do
            mon.is_target = true
            mon.p_loss = tonumber(player.direct_p_loss) or 0
            mon.player_dead = player.dead
        end
    end

    return result
end

-- -----------------------------------------------------------------------------
-- 地图 / 安全判定
-- -----------------------------------------------------------------------------

function Adapter:mapId(force)
    local now = self.clock and self.clock:now() or os.time()
    if force or now - (self.map_checked or 0) >= (self.config.map_check_interval or 30) then
        self.map_checked = now
        if not self.player_base or self.player_base <= 0 then self:resolveBases() end

        local playerPtr = readPtr(self.player_base, 0x50)
        local mapPtr = readPtr(playerPtr, 0x7D20)
        local id = read(mapPtr + 0xB88, "int")
        if id > 0 and id < 100000 then self.map_id = id end
    end
    return self.map_id
end

function Adapter:isTown(mapId)
    local towns = self.config.town_maps or {}
    return towns[mapId or self.map_id] == true
end

function Adapter:canIntervene(mon, player)
    local guard = self.config.safe_guard or {}
    if guard.require_monster_alive ~= false then
        -- 血量读不到时不能当作存活放行，宁可放弃代理
        if not mon or mon.dead or mon.hp_valid ~= true then
            return false, "monster_dead"
        end
    end
    local minHpRatio = tonumber(guard.min_hp_ratio) or 0.05
    if minHpRatio > 0 and mon and mon.hp_valid == true then
        local hpMax = tonumber(mon.hp_max) or 0
        local hp = tonumber(mon.hp) or 0
        if hpMax > 0 and (hp / hpMax) < minHpRatio then
            return false, "monster_low_hp"
        end
    end
    if guard.require_player_alive ~= false then
        if not player or not player.hp_valid then return false, "player_unreadable" end
        if player.dead then return false, "player_dead" end
    end
    if guard.require_in_quest ~= false then
        local map = self.map_id
        if not map or map == 0 or self:isTown(map) then return false, "not_in_quest" end
    end
    if guard.require_player_near ~= false then
        local maxDist = self.config.max_intercept_distance
        if maxDist and mon and mon.distance and mon.distance > maxDist then
            return false, "too_far"
        end
    end
    return true
end

-- -----------------------------------------------------------------------------
-- 写入：怪物 FSM
-- -----------------------------------------------------------------------------

function Adapter:setMonsterFSM(ptr, fsm)
    if type(ptr) ~= "number" or ptr < 0x10000 then return false end
    if type(fsm) ~= "number" or fsm <= 0 then return false end
    if self.config.ForbiddenFSM and self.config.ForbiddenFSM[fsm] then return false end

    if fastSetMonsterFsm then
        if fastSetMonsterFsm(ptr, fsm) == true then return true end
    end

    if not HAS.setAddressData then return false end

    -- 按 旧引擎 源码 Game_Player_RunFsmAction 写 4 个字段：
    --   0x6284=type, 0x6288=id, 0x628C=type, 0x6290=id
    -- 其中前两个是 v5 已验证的怪物请求字段，后两个按源码补全（写失败不影响主请求）。
    local r1 = MHW_AILearn_SetAddressData(ptr + 0x6284, "int", 1)
    if r1 == false then return false end

    local r2 = MHW_AILearn_SetAddressData(ptr + 0x6288, "int", fsm)
    if r2 == false then
        -- 回滚，避免留下「有请求标记但没有目标动作」的中间态
        MHW_AILearn_SetAddressData(ptr + 0x6284, "int", 0)
        return false
    end

    MHW_AILearn_SetAddressData(ptr + 0x628C, "int", 1)
    MHW_AILearn_SetAddressData(ptr + 0x6290, "int", fsm)
    return true
end

-- 让怪物面向玩家（实验性：只写实体四元数，不保证影响 AI 目标判定）
function Adapter:facePlayer(ptr)
    if type(ptr) ~= "number" or ptr < 0x10000 then return false end
    local p = self.frame_player or self.player
    if not p or not p.valid then return false end

    local mx = read(ptr + 0x160, "float")
    local mz = read(ptr + 0x168, "float")
    local dx = (p.x or 0) - mx
    local dz = (p.z or 0) - mz
    if math.abs(dx) < 0.001 and math.abs(dz) < 0.001 then return false end

    local yaw = math.atan(dx, dz)
    if not HAS.setAddressData then return false end
    local half = yaw * 0.5
    if MHW_AILearn_SetAddressData(ptr + 0x170, "float", math.cos(half)) == false then return false end
    if MHW_AILearn_SetAddressData(ptr + 0x174, "float", 0) == false then return false end
    if MHW_AILearn_SetAddressData(ptr + 0x178, "float", math.sin(half)) == false then return false end
    return MHW_AILearn_SetAddressData(ptr + 0x17C, "float", 0) ~= false
end

-- -----------------------------------------------------------------------------
-- 按键
-- -----------------------------------------------------------------------------

function Adapter:key(vk)
    local E = _G.MHW_AILearn
    if not E or type(E.keypad) ~= "function" then return false end
    local ok, pressed = pcall(E.keypad, vk)
    return ok and pressed == true
end

function Adapter:hasApi()
    return apiReady()
end

return Adapter
