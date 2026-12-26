-- ai/weight_pair.lua
-- =============================================================================
-- 成对权重工具：把“两个方向/两种状态各一个权重计数”的重复逻辑合并统一
--   * 适用：A 攻击/待机权重、A 前/后方向重量、飞行/地面权重等
--   * 统一约定：每个权重为 0..cap 的计数（如 51/50），每次仅对一个方向加减
--   * 统一提供：读取、累加封顶、整表裁剪、比例门控、模糊偏置
-- =============================================================================

local WeightPair = {}

local function num(v)
    local n = tonumber(v)
    if not n or n ~= n then return 0 end
    return n
end

-- 读取单个权重（map 可为 nil）
function WeightPair.get(map, key)
    if type(map) ~= "table" then return 0 end
    return num(map[key])
end

-- 累加单个权重并封顶（step 默认 1，cap<=0 表示不封顶）
function WeightPair.bump(map, key, step, cap)
    if type(map) ~= "table" then return 0 end
    local value = num(map[key]) + (tonumber(step) or 1)
    if value < 0 then value = 0 end
    if cap and cap > 0 and value > cap then value = cap end
    map[key] = value
    return value
end

-- 整表裁剪：超上限收回到 cap，负值归 0；返回是否有改动
function WeightPair.clampAll(map, cap)
    if type(map) ~= "table" then return false end
    local changed = false
    for key, value in pairs(map) do
        local n = num(value)
        if cap and cap > 0 and n > cap then
            map[key] = cap
            changed = true
        elseif n < 0 then
            map[key] = 0
            changed = true
        end
    end
    return changed
end

-- 单个权重裁剪（返回裁剪后的值，不写回）
function WeightPair.clamp(value, cap)
    local n = num(value)
    if n < 0 then n = 0 end
    if cap and cap > 0 and n > cap then n = cap end
    return n
end

-- 单值是否封顶（cap<=0 视为不封顶）
function WeightPair.capped(value, cap)
    return cap ~= nil and cap > 0 and num(value) >= cap
end

-- 一组成对权重两侧都达到各自上限时视为该组封顶（如 攻51+待50、前50+后51）
function WeightPair.bothCapped(a, b, capA, capB)
    return WeightPair.capped(a, capA) and WeightPair.capped(b, capB)
end

-- 比例门控：样本不足按 unknownAllow；否则 match/(a+b) >= ratio
function WeightPair.allowed(match, other, ratio, minSamples, unknownAllow)
    local definite = num(match) + num(other)
    if definite < num(minSamples or 5) then
        return unknownAllow == true
    end
    return (num(match) / definite) >= num(ratio or 0.5)
end

-- 模糊偏置：-1..1（正=偏向 match，负=偏向 other，0=无样本）
function WeightPair.bias(match, other)
    local total = num(match) + num(other)
    if total <= 0 then return 0 end
    return (num(match) - num(other)) / total
end

-- 数据表字段初始化：确保 data[field] 为表
function WeightPair.ensure(data, field)
    if type(data) ~= "table" then return {} end
    if type(data[field]) ~= "table" then data[field] = {} end
    return data[field]
end

return WeightPair
