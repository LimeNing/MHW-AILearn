-- ai_main.lua  (v6 入口)
-- =============================================================================
-- 保持与原版相同的入口文件名，旧引擎 加载本文件后：
--   on_init() 装配一次
--   on_time() 每帧驱动（内部按 sample_every_n_frames 抽帧）
--
-- v5 的入口逻辑已被本文件替换；旧 v5 模块归档、静态字典与 F6 迁移功能均已删除。
-- =============================================================================

-- All runtime scripts are embedded; require() is resolved by the runtime searcher.

-- 旧引擎 重载脚本不会重启 脚本虚拟机；清掉 v6 模块缓存，
-- 否则修改 ai/*.lua 后 reload 仍会使用旧模块。
if package and package.loaded then
    local stale = {}
    for name in pairs(package.loaded) do
        if type(name) == "string" and (name == "ai.main" or name:sub(1, 3) == "ai.") then
            stale[#stale + 1] = name
        end
    end
    for _, name in ipairs(stale) do package.loaded[name] = nil end
end

local Main = require("ai.main")

local started = false
local startErrors = 0

function on_init()
    started = Main:init()
end

function on_time()
    if not started then
        if startErrors >= 5 then return end
        startErrors = startErrors + 1
        started = Main:init()
        if not started then return end
    end

    local ok, err = xpcall(Main.tick, debug.traceback, Main)
    if not ok then
        Main.errorCount = (Main.errorCount or 0) + 1
        if Main.errorCount <= 5 then
            local msgZh = "[MHW-AILearn] 帧更新异常: " .. tostring(err)
            local msgEn = "[MHW-AILearn] Frame update error: " .. tostring(err)
            if type(MHW_AILearn_LogBilingual) == "function" then
                MHW_AILearn_LogBilingual(1, msgZh, msgEn)
            else
                print(msgZh)
            end
            if type(MHW_AILearn_ReportError) == "function" then
                MHW_AILearn_ReportError(msgZh)
            end
        end
    end
end
