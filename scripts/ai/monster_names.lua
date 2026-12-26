-- ai/monster_names.lua
-- 怪物名称对照表：由 MHWI任务相关数据表 by 白猫.xlsx 的 Monsters(boss) / Monsters(zako) 生成。
-- key = 游戏怪物 ID（十进制；日志 mon_id 中 em 后的三位数值，等于 Excel "Hex值" 的十六进制转十进制）
-- value = { 中文名, 英文名, 解包目录(参考) }
local MonsterNames = {}

MonsterNames.names = {
    [0] = { "蛮颚龙", "Anjanath", "em100_00" }, -- 0x00 Monsters(boss)
    [1] = { "火龙", "Rathalos", "em002_00" }, -- 0x01 Monsters(boss)
    [2] = { "草食龙", "[s] Aptonoth", "ems001_00" }, -- 0x02 Monsters(zako)
    [3] = { "贼龙", "[s] Jagras", "ems049_00" }, -- 0x03 Monsters(zako)
    [4] = { "熔山龙", "Zorah Magdaros", "em106_00" }, -- 0x04 Monsters(boss)
    [5] = { "香菇猪", "[s] Mosswine", "ems004_00" }, -- 0x05 Monsters(zako)
    [6] = { "咬鱼", "[s] Gajau", "ems029_00" }, -- 0x06 Monsters(zako)
    [7] = { "大贼龙", "Great Jagras", "em101_00" }, -- 0x07 Monsters(boss)
    [8] = { "冠突龙♂", "[s] Kestodon M", "ems051_00" }, -- 0x08 Monsters(zako)
    [9] = { "雌火龙", "Rathian", "em001_00" }, -- 0x09 Monsters(boss)
    [10] = { "樱火龙", "Pink Rathian", "em001_01" }, -- 0x0A Monsters(boss)
    [11] = { "苍火龙", "Azure Rathalos", "em002_01" }, -- 0x0B Monsters(boss)
    [12] = { "角龙", "Diablos", "em007_00" }, -- 0x0C Monsters(boss)
    [13] = { "黑角龙", "Black Diablos", "em007_01" }, -- 0x0D Monsters(boss)
    [14] = { "麒麟", "Kirin", "em011_00" }, -- 0x0E Monsters(boss)
    [15] = { "贝希摩斯", "Behemoth", "em121_00" }, -- 0x0F Monsters(boss)
    [16] = { "钢龙", "Kushala Daora", "em024_00" }, -- 0x10 Monsters(boss)
    [17] = { "炎妃龙", "Lunastra", "em026_00" }, -- 0x11 Monsters(boss)
    [18] = { "炎王龙", "Teostra", "em027_00" }, -- 0x12 Monsters(boss)
    [19] = { "熔岩龙", "Lavasioth", "em036_00" }, -- 0x13 Monsters(boss)
    [20] = { "恐暴龙", "Deviljho", "em043_00" }, -- 0x14 Monsters(boss)
    [21] = { "土砂龙", "Barroth", "em044_00" }, -- 0x15 Monsters(boss)
    [22] = { "爆锤龙", "Uragaan", "em045_00" }, -- 0x16 Monsters(boss)
    [23] = { "鹿首精", "Leshen", "em127_00" }, -- 0x17 Monsters(boss)
    [24] = { "毒妖鸟", "Pukei-Pukei", "em102_00" }, -- 0x18 Monsters(boss)
    [25] = { "灭尽龙", "Nergigante", "em103_00" }, -- 0x19 Monsters(boss)
    [26] = { "冥灯龙", "Xeno'Jiiva", "em105_00" }, -- 0x1A Monsters(boss)
    [27] = { "骚鸟", "Kulu-Ya-Ku", "em107_00" }, -- 0x1B Monsters(boss)
    [28] = { "眩鸟", "Tzitzi-Ya-Ku", "em120_00" }, -- 0x1C Monsters(boss)
    [29] = { "泥鱼龙", "Jyuratodus", "em108_00" }, -- 0x1D Monsters(boss)
    [30] = { "飞雷龙", "Tobi-Kadachi", "em109_00" }, -- 0x1E Monsters(boss)
    [31] = { "浮空龙", "Paolumu", "em110_00" }, -- 0x1F Monsters(boss)
    [32] = { "风漂龙", "Legiana", "em111_00" }, -- 0x20 Monsters(boss)
    [33] = { "大痹贼龙", "Great Girros", "em112_00" }, -- 0x21 Monsters(boss)
    [34] = { "惨爪龙", "Odogaron", "em113_00" }, -- 0x22 Monsters(boss)
    [35] = { "骨锤龙", "Radobaan", "em114_00" }, -- 0x23 Monsters(boss)
    [36] = { "尸套龙", "Vaal Hazak", "em115_00" }, -- 0x24 Monsters(boss)
    [37] = { "岩贼龙", "Dodogama", "em116_00" }, -- 0x25 Monsters(boss)
    [38] = { "绚辉龙", "Kulve Taroth", "em117_00" }, -- 0x26 Monsters(boss)
    [39] = { "爆鳞龙", "Bazelgeuse", "em118_00" }, -- 0x27 Monsters(boss)
    [40] = { "甲壳草食龙", "[s] Apceros", "ems002_00" }, -- 0x28 Monsters(zako)
    [41] = { "精灵鹿", "[s] Kelbi M", "ems003_00" }, -- 0x29 Monsters(zako)
    [42] = { "精灵鹿", "[s[ Kelbi F", "ems003_05" }, -- 0x2A Monsters(zako)
    [43] = { "巨甲虫", "[s] Hornetaur", "ems005_00" }, -- 0x2B Monsters(zako)
    [44] = { "巨峰", "[s] Vespoid", "ems006_00" }, -- 0x2C Monsters(zako)
    [45] = { "行翼龙", "[s] Mernos", "ems050_00" }, -- 0x2D Monsters(zako)
    [46] = { "冠突龙♀", "[s] Kestodon F", "ems051_05" }, -- 0x2E Monsters(zako)
    [47] = { "芳翼龙", "[s] Raphinos", "ems053_00" }, -- 0x2F Monsters(zako)
    [48] = { "猫蜥龙", "[s] Shamos", "ems054_00" }, -- 0x30 Monsters(zako)
    [49] = { "酸翼龙", "[s] Barnos", "ems055_00" }, -- 0x31 Monsters(zako)
    [50] = { "痹贼龙", "[s] Girros", "ems056_00" }, -- 0x32 Monsters(zako)
    [51] = { "古代鹿首精", "Ancient Leshen", "em127_01" }, -- 0x33 Monsters(boss)
    [52] = { "突击龙", "[s] Gastodon", "ems058_00" }, -- 0x34 Monsters(zako)
    [53] = { "响翼龙", "[s] Noios", "ems059_00" }, -- 0x35 Monsters(zako)
    [54] = { "散热器官", "[s] Magmacore 1", "ems060_00" }, -- 0x36 Monsters(zako)
    [55] = { "×副散热器官", "[s] Magmacore 2", "ems060_01" }, -- 0x37 Monsters(zako)
    [56] = { "奇面族", "[s] Gajalaka", "ems061_00" }, -- 0x38 Monsters(zako)
    [57] = { "小木桶", "[s]Small Barrel", "ems062_00" }, -- 0x39 Monsters(zako)
    [58] = { "大木桶", "[s]Large Barrel", "ems062_01" }, -- 0x3A Monsters(zako)
    [59] = { "木桩", "[s]Training Pole", "ems062_02" }, -- 0x3B Monsters(zako)
    [61] = { "轰龙", "Tigrex", "em032_00" }, -- 0x3D Monsters(boss)
    [62] = { "迅龙", "Nargacuga", "em037_00" }, -- 0x3E Monsters(boss)
    [63] = { "冰牙龙", "Barioth", "em042_00" }, -- 0x3F Monsters(boss)
    [64] = { "煌怒恐暴龙", "Savage Deviljho", "em043_05" }, -- 0x40 Monsters(boss)
    [65] = { "碎龙", "Brachydios", "em063_00" }, -- 0x41 Monsters(boss)
    [66] = { "斩龙", "Glavenus", "em080_00" }, -- 0x42 Monsters(boss)
    [67] = { "硫斩龙", "Acidic Glavenus", "em080_01" }, -- 0x43 Monsters(boss)
    [68] = { "雷颚龙", "Fulgur Anjanath", "em100_01" }, -- 0x44 Monsters(boss)
    [69] = { "水妖鸟", "Coral Pukei-Pukei", "em102_01" }, -- 0x45 Monsters(boss)
    [70] = { "歼世灭尽龙", "Ruiner Nergigante", "em103_05" }, -- 0x46 Monsters(boss)
    [71] = { "痹毒龙", "Viper Tobi-Kadachi", "em109_01" }, -- 0x47 Monsters(boss)
    [72] = { "浮眠龙", "Nightshade Paolumu", "em110_01" }, -- 0x48 Monsters(boss)
    [73] = { "霜翼风漂龙", "Shrieking Legiana", "em111_05" }, -- 0x49 Monsters(boss)
    [74] = { "凶爪龙", "Ebody Odogaron", "em113_01" }, -- 0x4A Monsters(boss)
    [75] = { "雾瘴尸套龙", "Blackveil Vaal Hazak", "em115_05" }, -- 0x4B Monsters(boss)
    [76] = { "红莲爆鳞龙", "Seething Bazelgeuse", "em118_05" }, -- 0x4C Monsters(boss)
    [77] = { "冰鱼龙", "Beotodus", "em122_00" }, -- 0x4D Monsters(boss)
    [78] = { "猛牛龙", "Banbaro", "em123_00" }, -- 0x4E Monsters(boss)
    [79] = { "冰呪龙", "Velkhana", "em124_00" }, -- 0x4F Monsters(boss)
    [80] = { "溟波龙", "Namielle", "em125_00" }, -- 0x50 Monsters(boss)
    [81] = { "天地煌啼龙", "Shara Ishvalda", "em126_00" }, -- 0x51 Monsters(boss)
    [82] = { "波波", "[s] Popo", "ems014_00" }, -- 0x52 Monsters(zako)
    [83] = { "雪鹿", "[s] Anteka", "ems016_00" }, -- 0x53 Monsters(zako)
    [84] = { "冰豺狼", "[s] Wulg", "ems063_00" }, -- 0x54 Monsters(zako)
    [85] = { "冬翼龙", "[s] Cortos", "ems064_00" }, -- 0x55 Monsters(zako)
    [86] = { "兽缠族", "[s] Boaboa", "ems061_01" }, -- 0x56 Monsters(zako)
    [87] = { "煌黑龙", "Alatreon", "em050_00" }, -- 0x57 Monsters(boss)
    [88] = { "金火龙", "Gold Rathian", "em001_02" }, -- 0x58 Monsters(boss)
    [89] = { "银火龙", "Silver Rathalos", "em002_02" }, -- 0x59 Monsters(boss)
    [90] = { "黑狼鸟", "Yian Garuga", "em018_00" }, -- 0x5A Monsters(boss)
    [91] = { "金狮子", "Rajang", "em023_00" }, -- 0x5B Monsters(boss)
    [92] = { "激昂金狮子", "Furious Rajang", "em023_05" }, -- 0x5C Monsters(boss)
    [93] = { "黑轰龙", "Brute Tigrex", "em032_01" }, -- 0x5D Monsters(boss)
    [94] = { "雷狼龙", "Zinogre", "em057_00" }, -- 0x5E Monsters(boss)
    [95] = { "狱狼龙", "Stygian Zinogre", "em057_01" }, -- 0x5F Monsters(boss)
    [96] = { "猛爆碎龙", "Raging Brachydios", "em063_05" }, -- 0x60 Monsters(boss)
    [97] = { "冥赤龙", "Safi'jiiva", "em104_00" }, -- 0x61 Monsters(boss)
    [98] = { "训练小车", "[s]Training Cart", "ems062_03" }, -- 0x62 Monsters(zako)
    [99] = { "战痕黑狼鸟", "Scarred Yian Garuga", "em018_05" }, -- 0x63 Monsters(boss)
    [100] = { "霜刃冰牙龙", "Frostfang Barioth", "em042_05" }, -- 0x64 Monsters(boss)
    -- 手动补充（Excel 只收录到 0x63）：黑龙游戏怪物 ID=101(0x65)，THK 思维表/解包目录为 em013_00 / em013_55
    [101] = { "黑龙", "Fatalis", "em013_00/em013_55" },
}

local names = MonsterNames.names

-- 解析 mon_id（em000_00 / 连招段ID em063_00:64-87）中的游戏怪物 ID 并返回名称；未收录返回 nil。
function MonsterNames.name(monId, english)
    if type(monId) ~= "string" then return nil end
    local id = tonumber(monId:match("^em(%d%d%d)"))
    if not id then id = tonumber(monId) end
    local e = id and names[id]
    if not e then return nil end
    return english and e[2] or e[1]
end

function MonsterNames.display(monId, english)
    local n = MonsterNames.name(monId, english)
    if n and n ~= "" then return n end
    return tostring(monId or "")
end

local function makeReplacer(english)
    return function(digits)
        local e = names[tonumber(digits)]
        if not e then return nil end
        local n = english and e[2] or e[1]
        if not n or n == "" then return nil end
        return n
    end
end

-- 预生成中/英替换闭包，避免每次日志替换都创建新函数
local replacerZh = makeReplacer(false)
local replacerEn = makeReplacer(true)

-- 把显示文本中的 em000_00 / em063_00:64-87 等怪物 ID 前缀替换为当前语言怪物名；未收录的 ID 保持原样。
function MonsterNames.localize(text, english)
    if type(text) ~= "string" or text == "" then return text end
    if not text:find("em%d%d%d") then return text end
    local r = english == true and replacerEn or replacerZh
    text = text:gsub("em(%d%d%d)_%d%d", function(d) return r(d) end)
    text = text:gsub("em(%d%d%d)", function(d) return r(d) end)
    return text
end

return MonsterNames
