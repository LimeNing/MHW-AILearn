local files = { "scripts/ai/action_pool.lua", "scripts/ai/adapter.lua", "scripts/ai/config.lua", "scripts/ai/core.lua", "scripts/ai/executor.lua", "scripts/ai/flying_trace.lua", "scripts/ai/flying_whitelist.lua", "scripts/ai/learner.lua", "scripts/ai/log_en.lua", "scripts/ai/log_text.lua", "scripts/ai/main.lua", "scripts/ai/micro_executor.lua", "scripts/ai/micro_pool.lua", "scripts/ai/miner.lua", "scripts/ai/policy.lua", "scripts/ai/register_learner.lua", "scripts/ai/register_probe.lua", "scripts/ai/report.lua", "scripts/ai/scoring.lua", "scripts/ai/skill_util.lua", "scripts/ai/store.lua", "scripts/ai/sim/run.lua", "scripts/ai/sim/tests.lua" }
local ok = true
for _, f in ipairs(files) do
    local chunk, err = loadfile(f)
    if not chunk then
        io.stderr:write(tostring(err) .. '\n')
        ok = false
    else
        print('OK ' .. f)
    end
end
if not ok then os.exit(1) end
