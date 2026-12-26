-- ai/log_text.lua
-- 仅用于日志/界面显示的文本映射，不改变任何内部逻辑值/数据键。
-- 未指定 english 参数时返回双语包装表，由 Log:emit 分别格式化中/英文日志。

local LogText = {}

local function isEnglish()
    return type(MHW_AILearn_GetLanguage) == "function" and MHW_AILearn_GetLanguage() == true
end

local MODE = {
    zh = {
        learning = "原生学习",
        fixed = "代理模式",
        off = "停用",
        native_single = "单招代理模式",
        native_combo = "连招代理模式",
        iterative_single = "迭代代理模式",
        iterative_combo = "迭代代理模式",
    },
    en = {
        learning = "native learning",
        fixed = "control mode",
        off = "disabled",
        native_single = "single-skill control mode",
        native_combo = "combo control mode",
        iterative_single = "iterative control mode",
        iterative_combo = "iterative control mode",
    },
}

local PHASE = {
    zh = { normal = "正常", benevolent = "善意", wounded = "受伤", low_hp = "低血", critical = "濒危" },
    en = { normal = "normal", benevolent = "benevolent", wounded = "wounded", low_hp = "low hp", critical = "critical" },
}

local DIRECTION = {
    zh = { front = "前", back = "后", left = "左", right = "右" },
    en = { front = "front", back = "back", left = "left", right = "right" },
}

local REASON = {
    zh = {
        forbidden = "禁用动作",
        timeout = "超时",
        max_len = "达到最大长度",
        flush = "主动结算",
        map_change = "地图切换",
        monster_lost = "怪物离开视野",
        mode_switch = "模式切换",
        write_failed = "代理失败",
        stuck = "连续代理失败",
        random_jump = "随机跳转",
        random_abort = "随机退出",
        invalid_step = "无效步骤",
        complete = "完成",
        player_dead = "玩家死亡",
        monster_dead = "怪物死亡或血量不可读",
        player_unreadable = "玩家血量不可读",
        not_in_quest = "不在任务地图",
        too_far = "距离过远",
        observe = "观察",
        auto = "自动",
        action_no_damage = "动作无伤害",
        action_hit = "动作命中",
        no_damage = "无伤害",
        damage = "造成伤害",
        next_event = "下一事件",
        disabled = "未启用",
        guard = "安全校验未通过",
        empty_pool = "安全池为空",
        ["学习结束"] = "学习结束",
        ["代理出招迭代保存"] = "代理出招迭代保存",
        ["观察越界保留"] = "观察越界保留",
        ["自动保存"] = "自动保存",
        ["手动保存"] = "手动保存",
        ["切回学习"] = "切回学习",
        ["地图切换"] = "地图切换",
        ["模式切换"] = "模式切换",
        ["无伤害"] = "无伤害",
        ["造成伤害"] = "造成伤害",
        ["加入"] = "加入",
        ["移除"] = "移除",
    },
    en = {
        forbidden = "forbidden move",
        timeout = "timeout",
        max_len = "max length reached",
        flush = "manual settle",
        map_change = "map change",
        monster_lost = "monster left view",
        mode_switch = "mode switch",
        write_failed = "control failed",
        stuck = "repeated control failed",
        random_jump = "random jump",
        random_abort = "random exit",
        invalid_step = "invalid step",
        complete = "completed",
        player_dead = "player dead",
        monster_dead = "monster dead or HP unreadable",
        player_unreadable = "player HP unreadable",
        not_in_quest = "not in a quest map",
        too_far = "too far",
        observe = "observe",
        auto = "auto",
        action_no_damage = "action dealt no damage",
        action_hit = "action hit",
        no_damage = "no damage",
        damage = "damage",
        next_event = "next event",
        disabled = "disabled",
        guard = "safety check failed",
        empty_pool = "safe pool empty",
        ["学习结束"] = "learning finished",
        ["代理出招迭代保存"] = "control-attack iteration save",
        ["观察越界保留"] = "out-of-range retention",
        ["自动保存"] = "auto save",
        ["手动保存"] = "manual save",
        ["切回学习"] = "back to learning",
        ["地图切换"] = "map change",
        ["模式切换"] = "mode switch",
        ["无伤害"] = "no damage",
        ["造成伤害"] = "damage",
        ["加入"] = "join",
        ["移除"] = "remove",
    },
}

local function wrap(zh, en)
    return { __logtext = true, zh = tostring(zh), en = tostring(en) }
end

-- 文本包装表只读且按 (映射表, 值) 稳定：缓存后日志热路径不再每次分配临时表
local wrapCache = setmetatable({}, { __mode = "k" })

local function pair(map, value, fallback)
    if value ~= nil then
        local cache = wrapCache[map]
        if not cache then
            cache = {}
            wrapCache[map] = cache
        end
        local w = cache[value]
        if w then return w end
        local z = map.zh[value]
        local e = map.en[value]
        if z == nil then z = tostring(value) end
        if e == nil then e = tostring(value) end
        w = wrap(z, e)
        cache[value] = w
        return w
    end
    local z, e
    if type(fallback) == "table" and fallback.__logtext then
        z, e = fallback.zh, fallback.en
    elseif fallback ~= nil then
        z, e = tostring(fallback), tostring(fallback)
    else
        z, e = "未知", "unknown"
    end
    return wrap(z, e)
end

local function pick(english, value, fallback, map)
    local m = english and map.en or map.zh
    if value == nil then
        if type(fallback) == "table" and fallback.__logtext then
            return english and fallback.en or fallback.zh
        end
        if fallback ~= nil then return tostring(fallback) end
        return english and "unknown" or "未知"
    end
    if m[value] ~= nil then return m[value] end
    return tostring(value)
end

function LogText.isEnglish() return isEnglish() end
function LogText.word(zh, en) return wrap(zh, en) end

function LogText.modeName(value, english)
    if english == nil then return pair(MODE, value, nil) end
    return pick(english, value, nil, MODE)
end

function LogText.phaseName(value, english)
    if english == nil then return pair(PHASE, value, nil) end
    return pick(english, value, nil, PHASE)
end

function LogText.directionName(value, english)
    if english == nil then return pair(DIRECTION, value, nil) end
    return pick(english, value, nil, DIRECTION)
end

function LogText.reasonName(value, fallback, english)
    if english == nil then return pair(REASON, value, fallback) end
    return pick(english, value, fallback, REASON)
end

return LogText
