-- ai/flying_whitelist.lua
-- =============================================================================
-- 飞行白名单在线推演（权重 + 比例双条件版）
--
-- 标签口径（来自飞行追踪的 dy = y - ground_y）：
--   dy >= flying_whitelist_air_dy    (默认 201) -> 权重 +air_step
--   dy <  flying_whitelist_ground_dy (默认 100) -> 权重 -ground_step
--   两者之间 (100~201)                          -> 忽略
-- 权重范围 [0, max_weight(默认100)]；
-- 进入条件（三项同时满足）：
--   weight > 0、明确样本 air+ground >= min_samples(5)、air/(air+ground) >= air_ratio(0.5)；
-- 移除条件：weight 降到 0，或明确样本足够后飞行占比跌破 air_ratio（避免权重刷满 100 后长期不移除）。
-- 白名单随实机数据实时变化；变更按间隔汇总打印，并保存到：
--   <data_dir>/flying_whitelist/<mon_id>.lua
-- =============================================================================

local FlyingWhitelist = {}
FlyingWhitelist.__index = FlyingWhitelist
FlyingWhitelist.SCHEMA = 1
local LogText = require("ai.log_text")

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

-- 过渡动作池中的招式不计入飞行白名单（过渡/待机招式既不入样也不可作为飞行判定依据）
function FlyingWhitelist:isTransition(mon_id, fsm)
    local tp = self.transition_pool
    return tp ~= nil and tp.isAction ~= nil and tp:isAction(mon_id, fsm) == true
end

function FlyingWhitelist:path(mon_id)
    local safe = tostring(mon_id or "unknown"):gsub("[^%w_%-]", "_")
    return self.dir .. "/" .. safe .. ".lua"
end

function FlyingWhitelist:maxWeight()
    local v = tonumber(self.config.flying_whitelist_max_weight)
    if not v or v <= 0 then v = 100 end
    return v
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
    local savedWL = {}
    if type(data) == "table" and type(data.whitelist) == "table" then
        for _, f in ipairs(data.whitelist) do
            local n = tonumber(f)
            if n then savedWL[n] = true end
        end
    end
    if type(data) == "table" and type(data.fsms) == "table" then
        local maxW = self:maxWeight()
        for fsm, rec in pairs(data.fsms) do
            local f = tonumber(fsm)
            if f and type(rec) == "table" then
                local air = tonumber(rec.air) or 0
                local ground = tonumber(rec.ground) or 0
                local weight
                if type(rec.weight) == "number" then
                    weight = rec.weight
                else
                    -- 兼容旧版只记 air/ground 的文件：原白名单成员按净差迁移
                    if savedWL[f] then
                        weight = math.max(1, air - ground)
                    else
                        weight = 0
                    end
                end
                if weight < 0 then weight = 0 elseif weight > maxW then weight = maxW end
                st.fsms[f] = {
                    weight = weight,
                    air = air,
                    ground = ground,
                    in_whitelist = weight > 0,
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
    local weight = tonumber(rec.weight) or 0
    local air = tonumber(rec.air) or 0
    local ground = tonumber(rec.ground) or 0
    local definite = air + ground
    local ratio = definite > 0 and (air / definite) or 0
    local minSamples = tonumber(cfg.flying_whitelist_min_samples) or 5
    local ratioTh = tonumber(cfg.flying_whitelist_air_ratio) or 0.5
    -- 权重+比例双条件：weight>0（归零移除）且明确样本>=min_samples 且飞行占比>=air_ratio；
    -- 过渡动作一律排除
    local inList = weight > 0 and definite >= minSamples and ratio >= ratioTh
        and not self:isTransition(st.mon_id, fsm)
    local prev = rec.in_whitelist == true
    if inList ~= prev then
        rec.in_whitelist = inList
        st.dirty = true
        if not silent then
            st.changes[#st.changes + 1] = {
                fsm = fsm,
                added = inList,
                weight = weight,
                air = air,
                ground = ground,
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
        rec = { weight = 0, air = 0, ground = 0, in_whitelist = false }
        st.fsms[fsm] = rec
    end
    local maxW = self:maxWeight()
    if isAir then
        rec.air = (rec.air or 0) + 1
        local step = tonumber(cfg.flying_whitelist_air_step) or 1
        local w = (tonumber(rec.weight) or 0) + step
        if w > maxW then w = maxW end
        rec.weight = w
    else
        rec.ground = (rec.ground or 0) + 1
        local step = tonumber(cfg.flying_whitelist_ground_step) or 1
        local w = (tonumber(rec.weight) or 0) - step
        if w < 0 then w = 0 end
        rec.weight = w
    end
    st.dirty = true
    local changed = self:recomputeFsm(st, fsm, rec, false)
    if changed ~= nil and self.log then
        self.log:info("flying_wl_" .. tostring(mon_id) .. "_" .. tostring(fsm) .. (changed and "_add" or "_remove"),
            "[飞行白名单] %s 招式=%d %s | 高度=%s 地面高度=%s 高度差=%s | 权重=%.0f 飞行样本=%d 地面样本=%d",
            mon_id, fsm, LogText.word("加入", "join"),
            fmtHeight(y), fmtHeight(groundY), fmtHeight(dy),
            tonumber(rec.weight) or 0, tonumber(rec.air) or 0, tonumber(rec.ground) or 0)
    end
end

function FlyingWhitelist:getWhitelist(mon_id)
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
    local st = self.cache[mon_id]
    local rec = st and st.fsms[fsm]
    if rec == nil or rec.in_whitelist ~= true then return false end
    return not self:isTransition(mon_id, fsm)
end

function FlyingWhitelist:getWeight(mon_id, fsm)
    local st = self.cache[mon_id]
    local rec = st and st.fsms[fsm]
    return rec and (tonumber(rec.weight) or 0) or 0
end

function FlyingWhitelist:stats(mon_id)
    local st = self.cache[mon_id]
    local out = { fsms = 0, whitelist = 0, air = 0, ground = 0, weight_sum = 0 }
    if not st then return out end
    for _, rec in pairs(st.fsms) do
        out.fsms = out.fsms + 1
        out.air = out.air + (rec.air or 0)
        out.ground = out.ground + (rec.ground or 0)
        out.weight_sum = out.weight_sum + (rec.weight or 0)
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
        max_weight = self:maxWeight(),
        air_ratio = cfg.flying_whitelist_air_ratio or 0.5,
        min_samples = cfg.flying_whitelist_min_samples or 5,
        fsms = {},
        whitelist = self:getWhitelist(mon_id),
    }
    for fsm, rec in pairs(st.fsms) do
        out.fsms[fsm] = {
            weight = rec.weight or 0,
            air = rec.air or 0,
            ground = rec.ground or 0,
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
