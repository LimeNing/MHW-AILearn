-- ai/register_probe.lua
-- =============================================================================
-- 阶段 B.2/B.3：只读寄存器探测 + 可选事件窗口学习（不改权重、不写内存）
--
-- 插桩 THK 会把 AI 实际选择的 (table_code, exit_index) 写成 6 个十进制位，
-- 最后一个槽位是事件计数器。本模块只读这些寄存器并把事件打印到代理台。
--
-- 地址链（源码 register_mode.rs 注释，未实机验证）：
--   monster + 0x12278 -> AIData
--   AIData  + 0xAA8   -> cThinkEm
--   cThinkEm+ 0x630   -> 应等于 AIData（校验）
--   寄存器 = cThinkEm + 0x640 + 4*slot
--
-- B.3：配置 register_learning_enabled=true 时，把每个事件窗口的双方 HP 损失
-- 交给 register_learner.lua 写 journal（默认关闭；仍需先确认 B.2 读到事件）。
-- =============================================================================

local Probe = {}
Probe.__index = Probe

local function read(addr, kind)
    if type(addr) ~= "number" or addr < 0x10000 then return 0, false end
    if type(MHW_AILearn_GetAddressData) ~= "function" then return 0, false end
    local ok, v = pcall(MHW_AILearn_GetAddressData, addr, kind)
    if not ok or v == nil or v == false or type(v) ~= "number" then
        return 0, false
    end
    return v, true
end

local function readPtr(base, offset)
    if type(base) ~= "number" or base <= 0 then return 0 end
    if type(MHW_AILearn_GetAddress) ~= "function" then return 0 end
    local ok, v = pcall(MHW_AILearn_GetAddress, base, { offset })
    if not ok or type(v) ~= "number" then return 0 end
    return v
end

function Probe.new(core, config, log, adapter)
    local self = setmetatable({}, Probe)
    self.core = core
    self.log = log
    self.adapter = adapter
    self.slots = config.register_slots or { 14, 15, 16, 17, 18, 19 }
    self.manifest = {}
    self.manifest_path = nil
    self.last = {}          -- ptr -> {counter, table_code, option}
    self.reason_at = {}     -- ptr..reason -> last log time
    self.learner = nil
    self:setConfig(config)
    return self
end

function Probe:ensureLearner()
    local cfg = self.config
    if cfg.register_learning_enabled then
        if self.learner == nil then
            local ok, Learner = pcall(require, "ai.register_learner")
            if ok and type(Learner) == "table" then
                self.learner = Learner.new(self.core, cfg, self.log)
            else
                self.log:error("probe_learner", "寄存器学习模块加载失败: %s", tostring(Learner))
                self.learner = false
            end
        end
        if self.learner then self.learner:setConfig(cfg) end
    else
        self.learner = nil
    end
end

function Probe:setConfig(config)
    self.config = config
    self.slots = config.register_slots or self.slots

    local path = config.register_manifest
    if path ~= self.manifest_path then
        self.manifest_path = path
        self:loadManifest()
    end
    self:ensureLearner()
end

function Probe:loadManifest()
    self.manifest = {}
    local path = self.manifest_path
    if not path or path == "" then return end
    local data = self.core.loadLuaFile(path)
    if type(data) == "table" then
        self.manifest = data
        self.log:info("probe_manifest", "[寄存器探测] 寄存器清单已加载: %d 个选项（%s）",
            self.core.tableCount(data), tostring(path))
    else
        self.log:info("probe_manifest", "[寄存器探测] 未找到寄存器清单: %s（仍可打印原始事件）",
            tostring(path))
    end
end

function Probe:readEvent(mon)
    local ptr = mon.ptr
    local ai = readPtr(ptr, 0x12278)
    if ai <= 0 then return nil, "无 AIData" end

    local think = readPtr(ai, 0xAA8)
    if think <= 0 then return nil, "无 cThinkEm" end

    local back = readPtr(think, 0x630)
    if back ~= ai then return nil, "cThinkEm 反向引用不匹配" end

    local values = {}
    for i = 1, 6 do
        -- 源码：cThinkEm + 0x640 + 4*slot（slot 本身，不是 slot-1）
        local v, ok = read(think + 0x640 + 4 * self.slots[i], "int")
        if not ok then return nil, "寄存器读取失败" end
        values[i] = v
    end

    local table_code = values[1] * 100 + values[2] * 10 + values[3]
    local option = values[4] * 10 + values[5]
    local counter = values[6]
    if counter < 0 then counter = counter + 4294967296 end

    return {
        table_code = table_code,
        option = option,
        counter = counter,
        raw = values,
    }
end

-- 只读玩家当前 HP 比例；不更新 Adapter 的任何血量基准
function Probe:readPlayerRatio()
    local base = self.adapter and self.adapter.player_base
    if type(base) ~= "number" or base <= 0 then return nil end
    local ptr = readPtr(base, 0x50)
    if ptr <= 0 then return nil end
    local hpPtr = readPtr(ptr, 0x7630)
    if hpPtr <= 0 then return nil end
    local hp, hpOk = read(hpPtr + 0x64, "float")
    local max, maxOk = read(hpPtr + 0x60, "float")
    if not (hpOk and maxOk) or max <= 0 then return nil end
    return self.core.clamp(hp / max, 0, 1)
end

-- 只读怪物当前 HP 比例；不更新 Adapter 的任何血量基准
function Probe:readMonsterRatio(mon)
    if not mon or type(mon.ptr) ~= "number" then return nil end
    local hpPtr = readPtr(mon.ptr, 0x7670)
    if hpPtr <= 0 then return nil end
    local hp, hpOk = read(hpPtr + 0x64, "float")
    local max, maxOk = read(hpPtr + 0x60, "float")
    if not (hpOk and maxOk) or max <= 0 then return nil end
    return self.core.clamp(hp / max, 0, 1)
end

function Probe:logReason(mon, reason, now)
    local key = tostring(mon.ptr) .. "_" .. tostring(reason)
    if now - (self.reason_at[key] or 0) < 8 then return end
    self.reason_at[key] = now
    self.log:info("probe_err_" .. tostring(reason),
        "[寄存器探测] %s 读取失败: %s", tostring(mon.mon_id), tostring(reason))
end

function Probe:logEvent(mon, event, last, now)
    local id = event.table_code * 100 + event.option
    local meta = self.manifest[id]
    local name = meta and meta.table_id or "?"
    local missed = 0
    if last and event.counter > last.counter then
        missed = event.counter - last.counter - 1
    end

    if missed > 0 then
        if self.log then
            self.log:info("probe_event_" .. tostring(mon.mon_id) .. "_" .. tostring(name),
                "[寄存器探测] %s 表=%s 选项=%d 计数=%d 丢失=%d",
                tostring(mon.mon_id), tostring(name), event.option, event.counter, missed)
        end
    else
        if self.log then
            self.log:info("probe_event_" .. tostring(mon.mon_id) .. "_" .. tostring(name),
                "[寄存器探测] %s 表=%s 选项=%d 计数=%d",
                tostring(mon.mon_id), tostring(name), event.option, event.counter)
        end
    end
end

function Probe:update(mon, now)
    if not self.config.register_probe_enabled
        and not self.config.register_learning_enabled then return end
    if not mon or type(mon.ptr) ~= "number" then return end

    local event, reason = self:readEvent(mon)
    if not event then
        self:logReason(mon, reason, now)
        return
    end

    local meta = self.manifest[event.table_code * 100 + event.option]
    event.table_id = meta and meta.table_id or "?"

    if self.learner then
        self.learner:observe(mon, event, now,
            self:readPlayerRatio(), self:readMonsterRatio(mon))
    end

    if not self.config.register_probe_enabled then return end

    local last = self.last[mon.ptr]
    if last and last.counter == event.counter then
        -- 计数器不变时 option 不应变化；变化说明读取撕裂/清单不对
        if last.table_code ~= event.table_code or last.option ~= event.option then
            self:logEvent(mon, event, last, now)
        end
        return
    end

    self.last[mon.ptr] = event
    self:logEvent(mon, event, last, now)
end

function Probe:tick(monsters, now)
    if not self.config.register_probe_enabled
        and not self.config.register_learning_enabled then return end
    if type(monsters) ~= "table" then return end
    local seen = {}
    for _, mon in ipairs(monsters) do
        if mon and type(mon.ptr) == "number" then seen[mon.ptr] = true end
        self:update(mon, now)
    end
    if self.learner then self.learner:prune(seen) end
end

return Probe
