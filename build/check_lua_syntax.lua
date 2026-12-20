local files = {...}
local ok = true
for _, f in ipairs(files) do
    local chunk, err = loadfile(f)
    if not chunk then
        io.stderr:write(tostring(err) .. "\n")
        ok = false
    else
        print("OK " .. f)
    end
end
if not ok then os.exit(1) end
