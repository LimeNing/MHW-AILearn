-- ai/report.lua
-- =============================================================================
-- 报告与导出
--   * 代理台可读的战报摘要
--   * 全量 JSON 导出（便于 Excel / 网页 / Python 分析）
-- =============================================================================

local Report = {}
Report.__index = Report

function Report.new(core, config, log)
    local self = setmetatable({}, Report)
    self.core = core
    self.config = config
    self.log = log
    return self
end

function Report:setConfig(config)
    self.config = config
end

local function isArray(t)
    if type(t) ~= "table" then return false end
    local count = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
        count = count + 1
    end
    return count > 0 and count == #t
end

local function escape(s)
    s = tostring(s)
    s = s:gsub("\\", "\\\\")
    s = s:gsub('"', '\\"')
    s = s:gsub("\n", "\\n")
    s = s:gsub("\r", "\\r")
    s = s:gsub("\t", "\\t")
    return s
end

function Report.json(value, level)
    local t = type(value)
    level = level or 0

    if t == "nil" then return "null" end
    if t == "boolean" then return value and "true" or "false" end
    if t == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return "0" end
        return string.format("%.14g", value)
    end
    if t == "string" then return '"' .. escape(value) .. '"' end
    if t ~= "table" then return "null" end

    if isArray(value) then
        local parts = {}
        for i = 1, #value do parts[i] = Report.json(value[i], level + 1) end
        return "[" .. table.concat(parts, ",") .. "]"
    end

    local parts = {}
    local keys = {}
    for k in pairs(value) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then return ta == "number" end
        if ta == "number" then return a < b end
        return tostring(a) < tostring(b)
    end)
    for _, k in ipairs(keys) do
        parts[#parts + 1] = Report.json(tostring(k), level + 1) .. ":" .. Report.json(value[k], level + 1)
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

function Report:combosSorted(data, limit)
    local list = {}
    for key, c in pairs(data.combos or {}) do
        if type(c) == "table" then
            list[#list + 1] = { key = key, combo = c, score = c.score or 0 }
        end
    end
    table.sort(list, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return tostring(a.key) < tostring(b.key)
    end)
    if limit and #list > limit then
        local cut = {}
        for i = 1, limit do cut[i] = list[i] end
        return cut
    end
    return list
end

function Report:summary(data, limit)
    limit = limit or 5
    local mon_id = data.mon_id or "?"
    local stats = data.stats or {}
    local updated = data.updated_at and os.date("%m-%d %H:%M", data.updated_at) or "?"

    local lines = {
        string.format("[%s] 连招 %d 条 | 代理 %d 次 | 更新 %s",
            mon_id, self.core.tableCount(data.combos or {}), stats.attempts or 0, updated),
    }
    local top = self:combosSorted(data, limit)
    for i, e in ipairs(top) do
        local c = e.combo
        lines[#lines + 1] = string.format("  #%d %s | 分 %.2f | 样本 %d | 伤害 %.2f | 致死 %s",
            i, table.concat(c.sequence or {}, ">"), e.score,
            c.samples or 1, c.total_p_loss or 0, c.is_dead and "是" or "否")
    end
    if #top == 0 then lines[#lines + 1] = "  （还没有学到的连招）" end
    return table.concat(lines, "\n")
end

function Report:policyText(policy, limit)
    if not policy or not policy.combos then return "无策略" end
    limit = limit or 3
    local lines = {
        string.format("[%s] 候选连招 %d 组 | 安全池 %d 招",
            policy.mon_id or "?", #policy.combos, #policy.safe_pool),
    }
    for i = 1, math.min(limit, #policy.combos) do
        local meta = policy.combo_scores[i] or {}
        lines[#lines + 1] = string.format("  #%d %s | 分 %.2f | 样本 %d",
            i, table.concat(policy.combos[i], ">"), meta.score or 0, meta.samples or 0)
    end
    return table.concat(lines, "\n")
end

-- 导出全部怪物数据为单个 JSON
function Report:exportAll(dataMap, path)
    local monsters = {}
    local ids = {}
    for mon_id in pairs(dataMap) do ids[#ids + 1] = mon_id end
    table.sort(ids)

    for _, mon_id in ipairs(ids) do
        local d = dataMap[mon_id]
        local combos = {}
        for _, e in ipairs(self:combosSorted(d)) do
            local c = e.combo
            combos[#combos + 1] = {
                key = e.key,
                sequence = c.sequence,
                score = c.score or 0,
                best_score = c.best_score or c.score or 0,
                samples = c.samples or 1,
                hits = c.hits or 0,
                max_hit = c.max_hit or 0,
                total_p_loss = c.total_p_loss or 0,
                total_m_loss = c.total_m_loss or 0,
                duration = c.duration or 0,
                is_dead = c.is_dead and true or false,
            }
        end
        monsters[#monsters + 1] = {
            mon_id = mon_id,
            updated_at = d.updated_at or 0,
            stats = d.stats or {},
            combos = combos,
        }
    end

    local payload = {
        schema = 6,
        generated_at = os.time(),
        generated_at_text = os.date("%Y-%m-%d %H:%M:%S"),
        monsters = monsters,
    }

    path = path or ((self.config.data_dir or "MHW-AILearn/data") .. "/lab.json")
    local ok, err = self.core.writeFileAtomic(path, Report.json(payload))
    if not ok then
        self.log:error("report_export", "导出战报文件失败: %s", tostring(err))
        return false
    end
    self.log:info("report_export", "已导出战报: %s（%d 只怪物）", path, #monsters)
    return true
end

return Report
