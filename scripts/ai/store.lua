-- ai/store.lua
-- =============================================================================
-- 持久化层：每只怪物一个版本化数据文件
--   <data_dir>/monsters/em090_00.lua
--   <data_dir>/index.lua
--
-- 写入策略：确定性序列化 + 临时文件替换 + 备份轮转
-- 读取策略：loadstring 沙箱化 pcall，schema 不符则忽略（交给迁移工具）
-- =============================================================================

local Store = {}
Store.__index = Store
Store.SCHEMA = 6

local ensureDir
ensureDir = function(path)
    if _G.MHW_AILearn_DiskEnabled ~= true then return false end
    if type(path) ~= "string" or path == "" or path == "." then return false end
    if lfs and lfs.attributes and lfs.attributes(path) then return true end
    if not (lfs and lfs.mkdir) then return false end

    local ok = pcall(lfs.mkdir, path)
    if ok and lfs.attributes(path) then return true end

    -- 父目录不存在时逐级创建
    local parent = path:match("^(.*)/[^/]+$")
    if parent then ensureDir(parent) end
    ok = pcall(lfs.mkdir, path)
    return ok and lfs.attributes(path) ~= nil
end

function Store.new(core, config, log, clock)
    local self = setmetatable({}, Store)
    self.core = core
    self.config = config
    self.log = log
    self.clock = clock
    self.dir = config.data_dir or "MHW-AILearn/data"
    self.monster_dir = self.dir .. "/monsters"
    self.index_path = self.dir .. "/index.lua"
    self.index = nil
    self:ensureDirs()
    return self
end

function Store:setConfig(config)
    self.config = config
    -- 数据目录改变时不做迁移，只更新路径，避免运行中写错位置
    if config.data_dir and config.data_dir ~= self.dir then
        self.dir = config.data_dir
        self.monster_dir = self.dir .. "/monsters"
        self.index_path = self.dir .. "/index.lua"
        self.index = nil
        self:ensureDirs()
    end
end

function Store:ensureDirs()
    if not (self.core and self.core.diskEnabled) then return end
    if not (lfs and lfs.attributes) then return end
    ensureDir(self.dir)
    ensureDir(self.monster_dir)
end

function Store:monsterPath(mon_id)
    return self.monster_dir .. "/" .. mon_id .. ".lua"
end

function Store:backupPath(mon_id, i)
    return self.monster_dir .. "/" .. mon_id .. ".bak" .. i .. ".lua"
end

function Store:defaultData(mon_id)
    local now = os.time()
    return {
        schema = Store.SCHEMA,
        mon_id = mon_id,
        created_at = now,
        updated_at = now,
        version = 0,
        combos = {},
        arms = {},
        stats = {
            hunts = 0,
            attempts = 0,
            damage = 0,
        },
    }
end

-- -----------------------------------------------------------------------------
-- 读取
-- -----------------------------------------------------------------------------

function Store:loadMonster(mon_id)
    if type(mon_id) ~= "string" or mon_id == "" then return nil end

    local data, err = self.core.loadLuaFile(self:monsterPath(mon_id))
    if data and data.schema ~= Store.SCHEMA then
        self.log:info("store_schema", "%s 数据版本为 %s，跳过（可用迁移工具升级）",
            mon_id, tostring(data.schema))
        data = nil
    end

    -- 主文件缺失/损坏时回退到最近一份可用备份
    if not data then
        local count = self.config.backup_count or 0
        for i = 1, count do
            local backup = self.core.loadLuaFile(self:backupPath(mon_id, i))
            if type(backup) == "table" and backup.schema == Store.SCHEMA then
        self.log:info("store_recover", "%s 主文件不可用，已从 备份%d 恢复", mon_id, i)
                return self:normalize(mon_id, backup)
            end
        end
        if err then
            self.log:debug("store_load", "读取 %s 失败: %s", mon_id, tostring(err))
        end
        return nil
    end

    return self:normalize(mon_id, data)
end

function Store:normalize(mon_id, data)
    data.mon_id = data.mon_id or mon_id
    data.combos = type(data.combos) == "table" and data.combos or {}
    data.arms = type(data.arms) == "table" and data.arms or {}
    data.stats = type(data.stats) == "table" and data.stats or {}
    data.stats.hunts = data.stats.hunts or 0
    data.stats.attempts = data.stats.attempts or 0
    data.stats.damage = data.stats.damage or 0
    data.version = data.version or 0
    data.policy = nil -- 策略缓存不落盘，启动时按连招重建
    data.dirty = nil  -- 运行时标记，不属于持久化数据

    -- 修补缺失字段，避免旧文件/手改文件导致后续 nil 崩溃
    for key, c in pairs(data.combos) do
        if type(c) ~= "table" or type(c.sequence) ~= "table" then
            data.combos[key] = nil
        else
            c.key = key
            c.samples = c.samples or 1
            c.best_score = c.best_score or c.score or 0
            c.avg_score = c.avg_score or c.score or 0
            c.score = c.score or c.best_score
            c.len = c.len or #c.sequence
            c.hits = c.hits or 0
            c.max_hit = c.max_hit or 0
            c.duration = c.duration or 0
            c.total_p_loss = c.total_p_loss or 0
            c.total_m_loss = c.total_m_loss or 0
            c.is_dead = c.is_dead and true or false
        end
    end
    return data
end

function Store:exists(mon_id)
    if not (lfs and lfs.attributes) then return false end
    return lfs.attributes(self:monsterPath(mon_id)) ~= nil
end

-- -----------------------------------------------------------------------------
-- 写入
-- -----------------------------------------------------------------------------

function Store:rotateBackups(mon_id)
    if not (self.core and self.core.diskEnabled) then return end
    local count = self.config.backup_count or 0
    if count <= 0 then return end
    for i = count, 2, -1 do
        local src = self:backupPath(mon_id, i - 1)
        local dst = self:backupPath(mon_id, i)
        if lfs and lfs.attributes and lfs.attributes(src) then
            os.remove(dst)
            os.rename(src, dst)
        end
    end
    local main = self:monsterPath(mon_id)
    if lfs and lfs.attributes and lfs.attributes(main) then
        local first = self:backupPath(mon_id, 1)
        os.remove(first)
        os.rename(main, first)
    end
end

function Store:saveMonster(mon_id, data, reason)
    if not (self.core and self.core.diskEnabled) then
        data.updated_at = os.time()
        data.dirty = false
        self:updateIndex(mon_id, data)
        return true
    end
    data.updated_at = os.time()

    -- 以下都是运行时字段，不属于持久化数据
    local cachedPolicy = data.policy
    local cachedVersion = data.policy_version
    local cachedDirty = data.dirty
    data.policy = nil
    data.policy_version = nil
    data.dirty = nil

    local header = string.format(
        "-- MHW-AILearn v6 | %s | %s | combos=%d",
        mon_id,
        tostring(reason or "auto"),
        self.core.tableCount(data.combos)
    )
    local content = header .. "\nreturn " .. self.core.encode(data) .. "\n"

    self:rotateBackups(mon_id)
    local ok, err = self.core.writeFileAtomic(self:monsterPath(mon_id), content)

    data.policy = cachedPolicy
    data.policy_version = cachedVersion
    if ok then
        data.dirty = false
    else
        data.dirty = cachedDirty
    end

    if not ok then
        self.log:error("store_save", "保存 %s 失败: %s", mon_id, tostring(err))
        return false
    end
    self:updateIndex(mon_id, data)
    self.log:debug("store_save", "已保存 %s（%d 条连招）", mon_id, self.core.tableCount(data.combos))
    return true
end

-- -----------------------------------------------------------------------------
-- 索引
-- -----------------------------------------------------------------------------

function Store:updateIndex(mon_id, data)
    if not self.index then self:loadIndex() end
    self.index[mon_id] = {
        updated_at = data.updated_at or os.time(),
        combos = self.core.tableCount(data.combos),
        attempts = (data.stats and data.stats.attempts) or 0,
    }
end

function Store:loadIndex()
    if self.index then return self.index end
    self.index = {}
    local data = self.core.loadLuaFile(self.index_path)
    if type(data) == "table" then
        self.index = data
        return self.index
    end
    self:rebuildIndex()
    return self.index
end

function Store:rebuildIndex()
    self.index = {}
    if not (lfs and lfs.dir) then return self.index end
    local ok = pcall(function()
        for entry in lfs.dir(self.monster_dir) do
            if entry ~= "." and entry ~= ".." and entry:sub(-4) == ".lua"
                and not entry:find("%.bak%d+%.lua$") then
                local mon_id = entry:sub(1, -5)
                local data = self.core.loadLuaFile(self.monster_dir .. "/" .. entry)
                if type(data) == "table" and data.schema == Store.SCHEMA then
                    self.index[mon_id] = {
                        updated_at = data.updated_at or 0,
                        combos = self.core.tableCount(data.combos or {}),
                        attempts = (data.stats and data.stats.attempts) or 0,
                    }
                end
            end
        end
    end)
    if not ok then return self.index end
    return self.index
end

function Store:saveIndex()
    if not (self.core and self.core.diskEnabled) then return true end
    if not self.index then return true end
    local content = "-- MHW-AILearn v6 索引\nreturn " .. self.core.encode(self.index) .. "\n"
    return self.core.writeFileAtomic(self.index_path, content)
end

function Store:listMonsters()
    local list = {}
    for mon_id in pairs(self:loadIndex()) do
        list[#list + 1] = mon_id
    end
    table.sort(list)
    return list
end

return Store
