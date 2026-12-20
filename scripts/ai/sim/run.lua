-- ai/sim/run.lua
-- =============================================================================
-- 离线自检入口
--   在 mod 根目录（含 Lua/ 的目录）执行：
--       lua Lua/ai/sim/run.lua
--   或：
--       luajit Lua/ai/sim/run.lua
--
-- 退出码：0 = 全部通过，1 = 存在失败
-- 不依赖游戏，但「存储往返」用例需要 lfs 与系统临时目录；没有 lfs 时自动跳过该用例。
-- =============================================================================

package.path = package.path .. ";./Lua/?.lua;./Lua/modules/?.lua"

local ok, Tests = pcall(require, "ai.sim.tests")
if not ok then
    print("[TEST] 加载测试集失败: " .. tostring(Tests))
    os.exit(1)
end

local passed, failed, total = Tests.run()
if passed then
    os.exit(0)
else
    os.exit(1)
end
