-- ai/action_pool.lua
-- =============================================================================
-- 通用动作学习池（过渡动作池使用，按怪物 id 分文件）
--
-- 记录“没有命中、没有伤害”的 A 动作（fsm）：
--   * A 出招结束仍未造成玩家掉血 -> markNoHit；
--   * 一旦 A 造成玩家伤害 -> markHit，永久移出该池（hits>0 后不再加入）；
--   * 是否在池中：hits == 0 且 no_hits > 0。
--
-- 通过 opts 区分池：
--   key / name / header / listName / dirConfigKey / defaultDir / enabledConfigKey
-- 文件：<data_dir>/<defaultDir>/<mon_id>.lua
--   actions[fsm] = { samples, no_hits, hits }
--   <listName>   = { fsm1, fsm2, ... } 当前在池中的 A（升序）
-- =============================================================================

local ActionPool = {}
ActionPool.__index = ActionPool
ActionPool.SCHEMA = 1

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

function ActionPool.new(core, config, log, opts)
    local self = setmetatable({}, ActionPool)
    self.core = core
    self.config = config
    self.log = log
    opts = opts or {}
    self.key = opts.key or "action"
    self.name = opts.name or self.key
    self.header = opts.header or "MHW Action Pool"
    self.listName = opts.listName or "actions_list"
    self.dirConfigKey = opts.dirConfigKey
    self.defaultDir = opts.defaultDir or self.key
    self.enabledConfigKey = opts.enabledConfigKey or (self.key .. "_pool_enabled")
    self.cache = {}
    self.dir = nil
    self:setConfig(config)
    return self
end

function ActionPool:setConfig(config)
    self.config = config
    local dir = nil
    if self.dirConfigKey then dir = config[self.dirConfigKey] end
    if not dir then
        dir = (config.data_dir or "MHW-AILearn/data") .. "/" .. self.defaultDir
    end
    if dir ~= self.dir then
        self.dir = dir
        self.cache = {}
        ensureDir(dir)
    end
end

function ActionPool:isEnabled()
    return self.config[self.enabledConfigKey] ~= false
end

function ActionPool:path(mon_id)
    local safe = tostring(mon_id or "unknown"):gsub("[^%w_%-]", "_")
    return self.dir .. "/" .. safe .. ".lua"
end

function ActionPool:isInPool(rec)
    return rec ~= nil
        and (tonumber(rec.hits) or 0) == 0
        and (tonumber(rec.no_hits) or 0) > 0
end

function ActionPool:stateOf(mon_id)
    local st = self.cache[mon_id]
    if st then return st end
    local data = self.core.loadLuaFile(self:path(mon_id))
    if type(data) ~= "table" then data = {} end
    st = {
        mon_id = mon_id,
        actions = {},
        dirty = false,
    }
    if type(data.actions) == "table" then
        for fsm, rec in pairs(data.actions) do
            local f = tonumber(fsm)
            if f and type(rec) == "table" then
                st.actions[f] = {
                    samples = tonumber(rec.samples) or 0,
                    no_hits = tonumber(rec.no_hits) or 0,
                    hits = tonumber(rec.hits) or 0,
                }
            end
        end
    end
    self.cache[mon_id] = st
    return st
end

function ActionPool:record(mon_id, fsm)
    if type(mon_id) ~= "string" or mon_id == "" then return nil end
    if type(fsm) ~= "number" then return nil end
    local st = self:stateOf(mon_id)
    local rec = st.actions[fsm]
    if not rec then
        rec = { samples = 0, no_hits = 0, hits = 0 }
        st.actions[fsm] = rec
    end
    return st, rec
end

function ActionPool:markNoHit(mon_id, fsm)
    if not self:isEnabled() then return end
    local st, rec = self:record(mon_id, fsm)
    if not st then return end
    rec.samples = (rec.samples or 0) + 1
    rec.no_hits = (rec.no_hits or 0) + 1
    st.dirty = true
end

function ActionPool:markHit(mon_id, fsm)
    if not self:isEnabled() then return end
    local st, rec = self:record(mon_id, fsm)
    if not st then return end
    rec.samples = (rec.samples or 0) + 1
    rec.hits = (rec.hits or 0) + 1
    st.dirty = true
end

-- 重新视为过渡动作（伤害数据错误时）：清空命中计数并记一次未命中，
-- 后续由常规过渡逻辑重新判定（再次造成直接伤害则移出为攻击，否则保持为待机过渡）。
function ActionPool:markTransition(mon_id, fsm)
    if not self:isEnabled() then return end
    local st, rec = self:record(mon_id, fsm)
    if not st then return end
    rec.samples = (rec.samples or 0) + 1
    rec.no_hits = (rec.no_hits or 0) + 1
    rec.hits = 0
    st.dirty = true
end

-- 统一查询接口：A 是否在当前池中
function ActionPool:isAction(mon_id, fsm)
    if not self:isEnabled() then return false end
    if type(fsm) ~= "number" then return false end
    local st = self:stateOf(mon_id)
    return st ~= nil and self:isInPool(st.actions[fsm])
end

function ActionPool:getActions(mon_id)
    local st = self:stateOf(mon_id)
    local out = {}
    if not st then return out end
    for fsm, rec in pairs(st.actions) do
        if self:isInPool(rec) then out[#out + 1] = fsm end
    end
    table.sort(out)
    return out
end

function ActionPool:stats(mon_id)
    local st = self:stateOf(mon_id)
    local out = { actions = 0, active = 0 }
    if not st then return out end
    for _, rec in pairs(st.actions) do
        out.actions = out.actions + 1
        if self:isInPool(rec) then out.active = out.active + 1 end
    end
    return out
end

function ActionPool:save(mon_id, reason)
    local st = self.cache[mon_id]
    if not st or not st.dirty then return true end
    if not (self.core and self.core.diskEnabled) then
        st.dirty = false
        return true
    end
    local out = {
        schema = ActionPool.SCHEMA,
        mon_id = mon_id,
        updated_at = os.time(),
        actions = {},
    }
    out[self.listName] = self:getActions(mon_id)
    for fsm, rec in pairs(st.actions) do
        out.actions[fsm] = {
            samples = rec.samples or 0,
            no_hits = rec.no_hits or 0,
            hits = rec.hits or 0,
        }
    end
    local header = string.format("-- %s | %s | %s",
        self.header, tostring(mon_id), tostring(reason or "auto"))
    local content = header .. "\nreturn " .. self.core.encode(out) .. "\n"
    local ok, err = self.core.writeFileAtomic(self:path(mon_id), content)
    if not ok then
        self.log:error(self.key .. "_pool_save", "保存 %s 失败: %s", tostring(mon_id), tostring(err))
        return false
    end
    st.dirty = false
    return true
end

function ActionPool:flush(reason)
    for mon_id in pairs(self.cache) do
        self:save(mon_id, reason)
    end
end

return ActionPool
