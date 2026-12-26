-- ai/flying_whitelist.lua
-- =============================================================================
-- 飞行白名单在线推演（权重 + 比例双条件版）
--
-- 标签口径（来自飞行追踪的 dy = y - ground_y）：
--   dy >= flying_whitelist_air_dy    (默认 201) -> 飞行权重 +air_step
--   dy <  flying_whitelist_ground_dy (默认 100) -> 地面权重 +ground_step
--   两者之间 (100~201)                          -> 忽略
-- 成对权重（仿攻击/待机）：飞行权重 0-51（上限 micro/flying_whitelist_air_cap）、
-- 地面权重 0-50（上限 flying_whitelist_ground_cap）；无模糊边界；
-- 进入条件（三项同时满足）：
--   飞行权重 > 0、明确样本（飞行权重+地面权重）>= min_samples(5)、飞行权重/总权重 >= air_ratio(0.5)；
-- 移除条件：飞行占比跌破 air_ratio，或样本不足（过渡动作一律排除）。
-- 白名单随实机数据实时变化；变更按间隔汇总打印，并保存到：
--   <data_dir>/flying_whitelist/<mon_id>.lua
-- =============================================================================

local FlyingWhitelist = {}
FlyingWhitelist.__index = FlyingWhitelist
FlyingWhitelist.SCHEMA = 1
local LogText = require("ai.log_text")
local WeightPair = require("ai.weight_pair")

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

local function fmtHeight(v)
    if type(v) == "number" then return string.format("%.0f", v) end
    return "-"
end

function FlyingWhitelist.new(core, config, log)
    local self = setmetatable({}, FlyingWhitelist)
    self.core = core
    self.config = config
    self.log = log
    self.cache = {}
    self.dir = nil
    self:setConfig(config)
    return self
end

function FlyingWhitelist:setConfig(config)
    self.config = config
    local dir = config.flying_whitelist_dir
        or ((config.data_dir or "MHW-AILearn/data") .. "/flying_whitelist")
    if dir ~= self.dir then
        self.dir = dir
        self.cache = {}
        ensureDir(dir)
        return
    end
    -- 参数变化（F9）：只同步 in_whitelist 标记，不修改权重
    for _, st in pairs(self.cache) do
        self:recomputeAll(st, true)
    end
end

-- 飞行白名单学习仅对怪物白名单内的怪物启用（审核后的飞行怪物列表）；
-- 支持完整 mon_id（em001_00）或种类前缀（em001）匹配；不在列表的怪物不学习、灰区不判定
function FlyingWhitelist:isMonsterAllowed(mon_id)
    local wl = self.config and self.config.flying_monster_whitelist
    if type(wl) ~= "table" then return false end
    if type(mon_id) ~= "string" or mon_id == "" then return false end
    if wl[mon_id] == true then return true end
    local kind = mon_id:match("^(em%d+)_") or mon_id
    return wl[kind] == true
end

-- 过渡动作池中的招式不计入飞行白名单（过渡/待机招式既不入样也不可作为飞行判定依据）
function FlyingWhitelist:isTransition(mon_id, fsm)
    local tp = self.transition_pool
    return tp ~= nil and tp.isAction ~= nil and tp:isAction(mon_id, fsm) == true
end

function FlyingWhitelist:path(mon_id)
    local safe = tostring(mon_id or "unknown"):gsub("[^%w_%-]", "_")
    return self.dir .. "/" .. safe .. ".lua"
end

function FlyingWhitelist:_capOf(configKey, default)
    local v = tonumber(self.config[configKey])
    if not v or v <= 0 then v = default end
    return v
end

function FlyingWhitelist:airCap()
    return self:_capOf("flying_whitelist_air_cap", 51)
end

function FlyingWhitelist:groundCap()
    return self:_capOf("flying_whitelist_ground_cap", 50)
end

function FlyingWhitelist:stateOf(mon_id)
    local st = self.cache[mon_id]
    if st then return st end
    local data = self.core.loadLuaFile(self:path(mon_id))
    st = {
        mon_id = mon_id,
        fsms = {},
        changes = {},
        dirty = false,
        last_report = os.time(),
        reported_once = false,
    }
    if type(data) == "table" and type(data.fsms) == "table" then
        local airCap = self:airCap()
        local groundCap = self:groundCap()
        for fsm, rec in pairs(data.fsms) do
            local f = tonumber(fsm)
            if f and type(rec) == "table" then
                -- 新存档：air_weight/ground_weight；旧存档：air/ground 样本计数或单值 weight
                local airW = tonumber(rec.air_weight)
                local groundW = tonumber(rec.ground_weight)
                if airW == nil or groundW == nil then
                    airW = tonumber(rec.air) or 0
                    groundW = tonumber(rec.ground) or 0
                    if airW == 0 and groundW == 0 and type(rec.weight) == "number" then
                        if rec.weight >= 0 then airW = rec.weight else groundW = -rec.weight end
                    end
                end
                airW = WeightPair.clamp(airW, airCap)
                groundW = WeightPair.clamp(groundW, groundCap)
                st.fsms[f] = {
                    air_weight = airW,
                    ground_weight = groundW,
                    in_whitelist = false,
                }
            end
        end
    end
    self.cache[mon_id] = st
    self:recomputeAll(st, true)
    return st
end

function FlyingWhitelist:recomputeFsm(st, fsm, rec, silent)
    local cfg = self.config
    local airW = WeightPair.clamp(WeightPair.get(rec, "air_weight"), self:airCap())
    local groundW = WeightPair.clamp(WeightPair.get(rec, "ground_weight"), self:groundCap())
    rec.air_weight = airW
    rec.ground_weight = groundW
    local definite = airW + groundW
    local ratio = definite > 0 and (airW / definite) or 0
    local ratioTh = tonumber(cfg.flying_whitelist_air_ratio) or 0.5
    -- 成对权重（飞行上限51/地面上限50）+比例门：飞行权重>0、样本>=min_samples、飞行占比>=air_ratio；
    -- 无模糊边界；过渡动作一律排除
    local inList = airW > 0 and WeightPair.allowed(airW, groundW, ratioTh,
        tonumber(cfg.flying_whitelist_min_samples) or 5, false)
        and not self:isTransition(st.mon_id, fsm)
    local prev = rec.in_whitelist == true
    if inList ~= prev then
        rec.in_whitelist = inList
        st.dirty = true
        if not silent then
            st.changes[#st.changes + 1] = {
                fsm = fsm,
                added = inList,
                air_weight = airW,
                ground_weight = groundW,
                ratio = ratio,
            }
        end
        return inList
    end
    return nil
end

function FlyingWhitelist:recomputeAll(st, silent)
    for fsm, rec in pairs(st.fsms or {}) do
        self:recomputeFsm(st, fsm, rec, silent)
    end
end

-- 每个飞行追踪事件调用一次（init/fsm/rise/fall/sample）
function FlyingWhitelist:observe(mon_id, fsm, dy, y, groundY)
    local cfg = self.config
    if cfg.flying_whitelist_enabled == false then return end
    if type(mon_id) ~= "string" or mon_id == "" then return end
    if not self:isMonsterAllowed(mon_id) then return end
    if type(fsm) ~= "number" or type(dy) ~= "number" then return end
    if self:isTransition(mon_id, fsm) then return end
    local airDy = cfg.flying_whitelist_air_dy or 201
    local groundDy = cfg.flying_whitelist_ground_dy or 100
    local isAir = dy >= airDy
    local isGround = dy < groundDy
    if not isAir and not isGround then return end

    local st = self:stateOf(mon_id)
    st.last_y = y
    st.last_ground = groundY
    st.last_dy = dy
    st.last_fsm = fsm
    local rec = st.fsms[fsm]
    if not rec then
        rec = { air_weight = 0, ground_weight = 0, in_whitelist = false }
        st.fsms[fsm] = rec
    end
    if isAir then
        WeightPair.bump(rec, "air_weight", tonumber(cfg.flying_whitelist_air_step) or 1, self:airCap())
    else
        WeightPair.bump(rec, "ground_weight", tonumber(cfg.flying_whitelist_ground_step) or 1, self:groundCap())
    end
    st.dirty = true
    local changed = self:recomputeFsm(st, fsm, rec, false)
    if changed ~= nil and self.log then
        self.log:info("flying_wl_" .. tostring(mon_id) .. "_" .. tostring(fsm) .. (changed and "_add" or "_remove"),
            "[飞行白名单] %s 招式=%d %s | 高度=%s 地面高度=%s 高度差=%s | 飞行权重=%d 地面权重=%d",
            mon_id, fsm, LogText.word("加入", "join"),
            fmtHeight(y), fmtHeight(groundY), fmtHeight(dy),
            WeightPair.get(rec, "air_weight"), WeightPair.get(rec, "ground_weight"))
    end
end

function FlyingWhitelist:getWhitelist(mon_id)
    if not self:isMonsterAllowed(mon_id) then return {} end
    local st = self.cache[mon_id]
    if not st then return {} end
    local list = {}
    for fsm, rec in pairs(st.fsms) do
        if rec.in_whitelist == true and not self:isTransition(mon_id, fsm) then
            list[#list + 1] = fsm
        end
    end
    table.sort(list)
    return list
end

function FlyingWhitelist:isWhitelisted(mon_id, fsm)
    if not self:isMonsterAllowed(mon_id) then return false end
    local st = self.cache[mon_id]
    local rec = st and st.fsms[fsm]
    if rec == nil or rec.in_whitelist ~= true then return false end
    return not self:isTransition(mon_id, fsm)
end

function FlyingWhitelist:getWeight(mon_id, fsm)
    local st = self.cache[mon_id]
    local rec = st and st.fsms[fsm]
    return rec and (tonumber(rec.air_weight) or 0) or 0
end

function FlyingWhitelist:stats(mon_id)
    local st = self.cache[mon_id]
    local out = { fsms = 0, whitelist = 0, air = 0, ground = 0, weight_sum = 0 }
    if not st then return out end
    for _, rec in pairs(st.fsms) do
        out.fsms = out.fsms + 1
        out.air = out.air + WeightPair.get(rec, "air_weight")
        out.ground = out.ground + WeightPair.get(rec, "ground_weight")
        out.weight_sum = out.weight_sum + WeightPair.get(rec, "air_weight") + WeightPair.get(rec, "ground_weight")
        if rec.in_whitelist then out.whitelist = out.whitelist + 1 end
    end
    return out
end

-- 周期汇总：每个被观察怪物间隔 flying_whitelist_print_interval 秒打印一次
-- （只有白名单发生变化或首次报告时打印，避免刷屏）
function FlyingWhitelist:tick(now, mons)
    local cfg = self.config
    if cfg.flying_whitelist_enabled == false then return end
    local interval = cfg.flying_whitelist_print_interval or 30
    if interval <= 0 then return end
    for _, mon in ipairs(mons or {}) do
        local mon_id = mon.mon_id
        if not (mon_id and self:isMonsterAllowed(mon_id)) then mon_id = nil end
        local st = mon_id and self.cache[mon_id]
        if st and (now - (st.last_report or 0)) >= interval then
            st.last_report = now
            if #st.changes > 0 or not st.reported_once then
                local added, removed = {}, {}
                for _, c in ipairs(st.changes) do
                    if c.added then
                        added[#added + 1] = tostring(c.fsm)
                    else
                        removed[#removed + 1] = tostring(c.fsm)
                    end
                end
                st.changes = {}
                st.reported_once = true
                local wl = self:getWhitelist(mon_id)
                if self.log then
                    self.log:info("flying_wl_summary_" .. tostring(mon_id),
                        "[飞行白名单] %s 白名单=%d | 新增=%s | 移除=%s | 高度=%s 地面高度=%s 高度差=%s",
                        tostring(mon_id), #wl,
                        #added > 0 and table.concat(added, ",") or "-",
                        #removed > 0 and table.concat(removed, ",") or "-",
                        fmtHeight(st.last_y), fmtHeight(st.last_ground), fmtHeight(st.last_dy))
                end
            end
        end
    end
end

function FlyingWhitelist:save(mon_id, reason)
    local st = self.cache[mon_id]
    if not st or not st.dirty then return true end
    if not (self.core and self.core.diskEnabled) then
        st.dirty = false
        return true
    end
    local cfg = self.config
    local out = {
        schema = FlyingWhitelist.SCHEMA,
        mon_id = mon_id,
        updated_at = os.time(),
        air_dy = cfg.flying_whitelist_air_dy or 201,
        ground_dy = cfg.flying_whitelist_ground_dy or 100,
        air_step = cfg.flying_whitelist_air_step or 1,
        ground_step = cfg.flying_whitelist_ground_step or 1,
        air_cap = self:airCap(),
        ground_cap = self:groundCap(),
        air_ratio = cfg.flying_whitelist_air_ratio or 0.5,
        min_samples = cfg.flying_whitelist_min_samples or 5,
        fsms = {},
        whitelist = self:getWhitelist(mon_id),
    }
    for fsm, rec in pairs(st.fsms) do
        out.fsms[fsm] = {
            air_weight = rec.air_weight or 0,
            ground_weight = rec.ground_weight or 0,
        }
    end
    local header = string.format("-- MHW Flying Whitelist | %s | %s",
        tostring(mon_id), tostring(reason or "auto"))
    local content = header .. "\nreturn " .. self.core.encode(out) .. "\n"
    local ok, err = self.core.writeFileAtomic(self:path(mon_id), content)
    if not ok then
        self.log:error("flying_whitelist_save", "保存 %s 失败: %s", tostring(mon_id), tostring(err))
        return false
    end
    st.dirty = false
    return true
end

function FlyingWhitelist:flush(reason)
    for mon_id in pairs(self.cache) do
        self:save(mon_id, reason)
    end
end

return FlyingWhitelist
