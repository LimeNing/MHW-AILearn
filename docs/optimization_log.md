# MHW-AILearn 优化档案

> 维护约定：每次实现/修改代码中的优化点，都在本档案追加一条记录（版本、日期、优化点、涉及文件、检测结果、观察/备注），方便后续继续优化、定位回退与保持行为一致。仅功能修复也建议记录其性能影响。
>
> **代码修改/优化流程（每次必须遵守）**：先想好逻辑 → 实现 → 检测 → 观察；确认无误后再优化 → 再检测 → 再观察，无误则通过。

## 工作流程

每次实现代码时按以下顺序执行，前一步未通过不得进入下一步：

1. **想好逻辑**：明确需求、边界条件、对象生命周期与预期行为；
2. **实现**：按确认后的逻辑编写/修改代码；
3. **检测**：语法检查、单元/模拟测试、必要的专项验证；
4. **观察**：复核改动与行为一致性、无副作用/回归；
5. **优化**：在行为不变的前提下优化性能与结构；
6. **再检测**：重新运行语法检查、测试与构建；
7. **再观察**：最终核对代码与产物，确认无误后才算通过。

流程与优化点均需记录在本档案中，供后续维护与回退参考。

## 记录模板

### vX.Y.Z（日期）
- 优化点：
- 涉及文件：
- 检测：
- 观察：
- 备注：

## v6.3.3（2026-12-26）

### 第一轮：每帧快照读取与玩家动作读取削减

- **C++ 快照读取合并**（`engine/src/lua/lua_fast.h`）
  - `ReadMonsterSnapshot` / `ReadPlayerSnapshot`：`hp_max@0x60 + hp@0x64` 合并为一次 8 字节 SEH 读取；`x/y/z@0x160` 合并为一次 12 字节读取；`frame@0x10C + frameEnd@0x114` 合并为一次 12 字节读取。
  - `System_Fast_GetFrameSnapshot` 每帧只调用一次 `GetTickCount64()`，并传入玩家/怪物读取（原来每只怪一次）。
  - 怪物/玩家指针缓存复用 `find` 迭代器，命中时直接赋值、未命中才 `emplace`，避免重复哈希查找。
- **玩家 fsm/lmt 并入 `PlayerSnapshot`**
  - C++ 在读取玩家快照时顺带读取 `fsm@0x6278`、`lmt 指针@0x468`、`lmt@0xE9C4`，写入快照字段 `fsm`、`lmt`、`action_valid`。
  - `Adapter:playerActionChanged` 优先使用快照值，去掉每帧 3~4 次 Lua→C 读取；无帧快照的回落路径也改为先取 `fastPlayerSnapshot` 再复用，动作变化语义不变（fsm 或 lmt 变化才算 `changed`）。
- **队伍掉血 hp_ptr 缓存**（`scripts/ai/adapter.lua` `partyLoss`）
  - 每个队员的 hp 指针缓存到 `party_hp_ptrs`，仅在 `refreshSlots` 或指针无效时重新读取。
- **Micro:update 热路径**（`scripts/ai/micro_executor.lua`）
  - 缓存 `self.config` 到局部 `cfg`；`progress`/`frame_end`/`frame` 直接使用快照数值，去掉每帧 `tonumber` 调用。

### 第二轮：飞行追踪、队伍快照与临时表复用

- **飞行追踪直接复用快照表**（`scripts/ai/adapter.lua` `traceFrame`）
  - 快照可用时直接返回 `ff.player` 与 `ff.monsters[ptr]`（仅补 `mon_id`），不再每 3 帧为每只怪复制 `ptr/fsm/x/y/z/frame/frame_end/progress/dead` 等约 10 个字段。
  - 已核对 `FlyingTrace:update` / `record` 仅依赖 `ptr`、`mon_id`、`dead`、`fsm`、`x/y/z`（快照表均具备）；慢路径保留原复制逻辑。
- **队伍掉血复用同帧本地玩家快照**（`scripts/ai/adapter.lua` `partyLoss`）
  - 当 `fast_frame_id == clock.frame`、`fast_frame.player == frame_player`、`valid/hp_valid/action_valid` 均为真且快照 `ptr` 等于队员指针时，直接复用快照的 `hp/hp_max/fsm/lmt`，避免重复 C 读取；不满足新鲜度条件时自动走原读取路径。
- **去掉热路径 `tonumber`**（`scripts/ai/micro_executor.lua` `trackTransition`、`scripts/ai/main.lua` `microFrame`）
  - `direct_p_loss`/`p_loss`/`party_p_loss`/`partyDirect` 直接按数值/`or 0` 使用；`v.direct` 直接比较。
- **临时表复用**（`scripts/ai/main.lua` `microFrame`）
  - 队伍直接受伤目标筛选复用 `self._direct_victims` 并在每次使用后清理尾部，避免每次掉血新建表。

### 检测与观察（v6.3.3）

- Lua 语法检查：OK（adapter/core/main/monster_names/micro_executor/micro_pool/skill_util/flying_trace）。
- sim 自检：**21 通过 / 0 失败 / 21 总计**。
- 专项测试：
  - `PLAYER SNAP TEST OK`（快照 action_valid 复用，fsm/lmt 变化判定）。
  - `TRACE SNAPSHOT TEST OK`（traceFrame 直接复用玩家/怪物快照表并补 mon_id）。
  - `NAMES LOG TEST OK`（名称映射/双语日志回归）。
- 构建：`build.bat` 成功，内嵌脚本 26 个，`build/deploy/nativePC/plugins/MHW-AILearn.dll` 更新。
- 观察结论：快照字段语义、伤害归因与飞行追踪行为保持不变；所有复用路径都有有效性/新鲜度校验，不满足时回落原路径；尚未做游戏内性能实测。
- 备注：按当前工作规则，本轮先同步本地三处（桌面 `MHW-AILearn.zip`、桌面 `MHW-AILearn cd`、游戏 `nativePC/plugins`），待实机测试后再同步 Git/Release。

## v6.3.4（2026-12-26）

### 修复：部分怪物（雷狼龙等）识别不到（`接口原始=0`）

- **问题定位**：`g_monsters` 只由 `Monster::ctor` / `Monster::dtor` 钩子维护。当某只怪的生成路径没有触发构造钩子（或钩子安装未成功）时，`MHW_AILearn_GetAllMonster` 返回空表，日志显示 `视野内没有怪物（接口原始=0 解析失败=0）`；而雷狼龙可见于画面中。
- **修复**（`src/mhwai_runtime.cpp`）：
  - 新增 `Monster::LaunchAction` 兜底钩子：怪物启动动作时，若该指针不在 `g_monsters`，用 SEH 安全读取 `ptr+0x12280`（id）/ `ptr+0x12288`（sub），校验合法后补入 `g_monsters`（已存在则跳过，不重复计数）。
  - 新增构造/析构/动作捕获计数器与钩子安装成功状态诊断日志（`怪物构造钩子已安装/安装失败` 等），不再只输出笼统的“已安装”。
  - 新增 `MHW_AILearn_GetMonsterHookStats` 接口，返回 `size/ctor/ctor_added/launch_added/dtor`。
- **诊断日志**（`scripts/ai/main.lua`、`scripts/ai/log_en.lua`）：`raw == 0` 时在无怪物日志后追加钩子统计（中英文），便于确认构造钩子/兜底钩子是否工作。

### 第三轮：最深度优化（同属 v6.3.4）

- **C++ 热路径指针缓存改为固定大小数组**（`engine/src/lua/lua_fast.h`）
  - 怪物/玩家指针缓存由 `thread_local std::unordered_map` 改为固定槽位数组（怪物 16 槽、玩家 8 槽）：线性匹配 + 空槽/最旧槽替换，彻底去掉每帧哈希查找、节点分配与过期清理。
  - 缓存语义不变：怪物缓存在 `fsm` 变化或超过 1 秒后重新解析指针；玩家缓存在 5 秒后重新解析 HP 指针。
- **队伍读取提前刷新快照**（`scripts/ai/main.lua` `partyTick`）
  - `partyTick` 在 `partyLoss` 前调用 `adapter:prepareFrame(last_monsters)`，使 `partyLoss` 能命中同帧本地玩家快照（`freshSnap`），不再为本地玩家重复读取 hp/fsm/lmt；`microFrame` 随后复用同一帧快照（`fast_frame_id` 拦截，不重复读内存）。
- **飞行追踪热路径**（`scripts/ai/flying_trace.lua`）
  - `setConfig` 中一次计算并缓存 `_observeEvery`（规避每怪每 3 帧的 `tonumber` + 比较）；`new()` 初始化时即调用 `setConfig`，确保配置生效。
  - `update`/`record` 直接使用 `mon.y`、`state.ground_y` 数值，去掉 `tonumber` 调用。

- **检测**：Lua 语法/名称映射/sim 自检通过；`build.bat` 编译通过（C++ 钩子与 Lua 内嵌脚本 26 个）；`MHW_AILearn_GetMonsterHookStats` 已注册。
- **观察**：原有 ctor/dtor 逻辑保持；LaunchAction 钩子只在表缺失时写入一次，正常已捕获怪物无额外表操作；日志格式新增英文映射；指针缓存数组语义与原 map 缓存一致；`partyTick` 仅刷新快照不改读取顺序/掉血累计；`FlyingTrace` 间隔缓存与原配置解析等价（默认 1.0，下限 0.05）。
- **备注**：本地三处同步后待实机确认；雷狼龙已在之前 6.3.4 测试中正常识别（日志显示“雷狼龙”名称）；本版本将同步 Git 并替换 v6.3.2 缺陷版为最新发布。

## v6.3.5（2026-12-26）

### 界面与配置
- 面板中文标题由“世界-智能代理”更名为“世界-怪物代理”（`src/ui/overlay.cpp` `kTitleZh`）；英文标题保持 `MHW-AILearn`。
- `F5` 一键自动代理学习默认关闭：`scripts/ai/config.lua` 的 `Config.auto_proxy_learning` 默认值 `true → false`；`F5` 仍可运行时开/关（不写盘）；README 中英文说明同步更新。
- 新增 `em101 → 黑龙 / Fatalis` 手动名称映射（`scripts/ai/monster_names.lua` `[101]`、`scripts/data/monster_id_map.csv`）；Excel 源表仅到 0x63，该条为游戏内实际 ID 手动补充，中文日志/英文面板与名称替换均生效。

### 优化点（第 4 轮热路径）
- **移除每帧怪物快照恒真字段 `fsm_valid`**：`SetMonsterSnapshotTable` 不再写入该字段（每只怪每帧少一次 Lua 表字段写入）；Lua 快照复用判断改为 `snap.fsm ~= nil`（`scripts/ai/adapter.lua` `traceFrame` / `readMonsterFrame`）。慢路径/采样表仍保留 `fsm_valid` 供 `executor`/`miner`/`main` 判断。
- **复用 `party_distances` 表**：`Main:applyPartyDamageTarget` 不再每次掉血分配 `{ minD, maxD }` 新表，直接复用怪物表上的 `party_distances` 并更新 [1]/[2]（`scripts/ai/main.lua`）。

### 大招不接管逻辑核查
- 当前 v6 代码（`scripts/ai`）中**不存在**“一个技能同时对 4 人造成 50% 伤害且自身无扣血即视为大招不接管”的判定。
- 旧版 v4.x 更新日志及旧版 `Lua/ai_config.lua` 仅保留“地图炮过滤”配置（`AoeHitThreshold=4`、`AoeDamageThreshold=3.0/2.0`，4 人且总伤害超阈值时拒绝学习），当前 v6 未迁移该实现；v6 的“不接管”条件只有 `ForbiddenFSM`/`ForbiddenTHK`、过渡动作池与 `safe_guard`（怪物/玩家存活、任务地图、距离）。
- 如需恢复该规则，需明确“自身无扣血”指怪物血量未减少、判定时点（观察中/触发前）及是否同时影响学习与代理，避免误伤正常多人战斗。

### 检测与观察
- 构建：`build.bat` 编译通过（C++ 面板标题/快照字段与 26 个内嵌脚本）。
- 测试：Lua 语法检查通过；名称映射测试（`em101_00` → 黑龙 / Fatalis）；快照复用/飞行追踪测试通过；sim 自检 21/21。
- 观察：`fsm_valid` 移除后快照复用只依赖 `fsm` 存在，慢路径与采样表语义不变；`party_distances` 复用不保留旧值（[2] 按需清空）；`em101` 映射不影响其它 ID；F5 初始为关，手动开启后可正常换图自动学习/代理。
- 备注：按本地优先规则先同步三处（桌面 zip、MHW-AILearn cd、游戏 nativePC/plugins），待实机确认后再同步 Git/Release v6.3.5。

## v6.3.6（2026-12-26）

### 修复：怪物钩子安装失败导致 `接口原始=0`
- 日志确认 14:06 启动时 `怪物构造钩子/析构钩子/动作兜底钩子` 全部安装失败（13:46 曾成功），导致 `g_monsters` 恒为空，与名称映射无关。
- `src/mhwai_runtime.cpp`：
  - `install_monster_hooks()` 改为**只补装缺失钩子**（已成功的钩子不再重建/覆盖）；安装诊断日志改为首次/全部成功/失败每 10 秒最多一次，避免重试刷屏。
  - 帧更新回调中每秒重试缺失的怪物钩子，覆盖加载时序或其它 mod 冲突导致的临时失败。
  - `MHW_AILearn_GetMonsterHookStats` 增加 `hook_ctor/hook_dtor/hook_launch` 安装状态字段。
- `scripts/ai/main.lua`：无怪物日志新增 `[代理] 怪物钩子安装状态：构造=%d 析构=%d 动作=%d`（中英文映射）。

### 重新校准：回滚 em101 临时映射 + 打印原始十六进制 ID
- 回滚 `scripts/ai/monster_names.lua` 的 `[101]` 与 `scripts/data/monster_id_map.csv` 的 `em101` 行。
- `scripts/ai/main.lua` 新增 `Main:logRawMonsterIds`：当怪物进入采集视野时，每个 `ptr/id/sub` 打印一次：
  `[代理] 怪物原始值：ptr=0x%X id=0x%X(%d) sub=0x%X(%d) mon_id=%s`（中英文映射），用于根据实际日志重新校准黑龙等未收录怪物 ID。

### F5 一键自动代理默认开启 + 无学习数据不自动 Del
- `scripts/ai/config.lua`：`Config.auto_proxy_learning` 默认恢复为 `true`。
- `Main:sample` 换图日志改为“到点若有怪物学习数据则自动执行 Del”；`Main:tick` 自动 Del 到点时先用 `Main:hasLearnedDataForMonsters` 检查当前地图怪物是否已有连招存档/单招池数据：
  - 有数据：正常 `onDelete` 进入代理；
  - 无数据：跳过本次自动 Del，保持学习模式并打印 `地图切换后无怪物学习数据，跳过自动 Del（保持学习模式）`（中英文）。
- `hasLearnedDataForMonsters` 判据：内存连招数据 `self.data[id].combos` 非空、存档文件 `store:exists(id)`、单招池内存 `entries` 非空或 `micro/<id>.lua` 文件存在（任一满足）。

### 恢复：大招不接管
- 条件（按用户确认）：同一招窗口内**同时对 ≥4 名玩家各造成 ≥50% 最大生命直接伤害**，且**怪物自身血量未减少**（`m_loss` 累计为 0）→ 判定为大招；**仅不接管本次出招**，学习/观察记录照常。
- 配置（`scripts/ai/config.lua`）：
  `micro_big_move_guard=true`、`micro_big_move_min_victims=4`、`micro_big_move_victim_loss=0.5`、`micro_big_move_require_no_self_loss=true`。
- `scripts/ai/adapter.lua`：`partyLoss` 增加 `party_loss_seq`，使每个队伍受击样本只被当前招消费一次。
- `scripts/ai/micro_executor.lua`：
  - `trackTransition` 按招累计 `a_victims[ptr]`（直接伤害）与 `a_m_acc`（怪物自身掉血），招切换时重置；满足条件置 `state.big_move=true`；
  - `Micro:update` 在触发接管前检测 `state.big_move`，命中则跳过接管并输出限频诊断 `[单招] 跳过 A=%d：大招（≥%d 人各 ≥%.0f%% 伤害且怪物未掉血），不接管本次出招`（中英文）；
  - `Micro:bridge` 同样在出招桥接前检查 `state.big_move` 或当前帧 `party_victims` 条件，命中返回 nil 不接管。

### 检测与观察
- Lua 语法检查通过；`em101` 回滚测试（`display('em101_00')` 保持原样）；配置默认值检查（`auto_proxy_learning==true`、大招阈值 4/0.5）；大招状态机测试（4 人各 0.5 且怪物无掉血→`big_move=true`；怪物掉血或人数不足→不触发）；sim 自检 21/21。
- C++ 构建通过（`build.bat`，26 个内嵌脚本）；钩子补装/重试逻辑通过编译。
- 观察：钩子重试仅在缺失时补装，不会覆盖已生效钩子；每个钩子失败最多 10 秒一条诊断；无怪物日志附加安装状态；原始 ID 日志每 `ptr/id/sub` 仅一条；F5 默认开启但无数据不 Del；大招判定只作用于接管，不改变 `trackTransition` 的学习/观察写入。
- 备注：本地三处先同步，待实机确认后同步 Git/Release v6.3.6。

## v6.3.7（2026-12-26）

### 重新校准黑龙 em 映射（按思维表文件）
- 依据用户提供的黑龙思维表文件名 `em013_00.thk` / `em013_55.thk`，黑龙对应 `em013` 的 `_00` 与 `_55` 子编号。
- `scripts/ai/monster_names.lua` 新增精确 `mon_id` 覆盖表 `MonsterNames.exactNames`（优先于按数字 ID 查表）：
  - `em013_00` → 黑龙 / Fatalis
  - `em013_55` → 黑龙 / Fatalis
  - 其余 `em013_xx` 仍按原表映射为黑角龙 / Black Diablos，避免误改其他子编号。
  - `name()`、`localize()` 同步支持精确 `emXXX_YY` 匹配（`em013_00:64-87` → `黑龙:64-87` / `Fatalis:64-87`）。
- `scripts/data/monster_id_map.csv` 追加两条手动精确映射参考行（`em013_00`、`em013_55`）。
- 保留 6.3.6 的原始十六进制 ID 日志（`[代理] 怪物原始值：ptr=... id=0x... sub=0x... mon_id=...`），用于后续继续校准未收录怪物。
- 检测：Lua 语法 OK；专项测试（`em013_00`/`em013_55` → 黑龙/Fatalis，`em013_01` → 黑角龙，`em101_00` 保持原样，`em000_00` → 蛮颚龙，localize 替换正确）；sim 21/21；DLL 构建成功。
- 备注：本地三处同步，待实机确认后同步 Git/Release。

## v6.3.8（2026-12-26）

### 纠正黑龙映射（区分“游戏 ID / Hex值”与“解包目录 / THK 名”）
- 依据数据表 `MHWI任务相关数据表 by 白猫.xlsx`：`Monsters(boss)` 的 `Hex值` 是游戏怪物 ID（日志 `mon_id` 使用该值），`代码` 列才是解包目录/THK 前缀：
  - `Hex 0D` = 13 → **黑角龙 / Black Diablos**，解包目录 `em007_01`；
  - 上一轮 v6.3.7 把解包目录 `em013_00/em013_55`（黑龙 THK 思维表名）当成游戏 ID 13 覆盖成黑龙，属于误判，已回滚。
- 黑龙为后续追加怪物，Excel 只收录到 0x63；此前黑龙战日志中的 `em101_00` 表明游戏 ID=101（0x65，与 0x63 之后顺延一致），解包目录/THK 为 `em013_00 / em013_55`。
- `scripts/ai/monster_names.lua`：
  - 移除 `MonsterNames.exactNames` 覆盖逻辑，`name()` / `localize()` 恢复按数字 ID 查表；
  - 新增 `[101] = { "黑龙", "Fatalis", "em013_00/em013_55" }`（对应此前日志 `em101_00`），第三列记录解包目录；
  - `[13]` 保持 `黑角龙 / Black Diablos / em007_01` 不变。
- `scripts/data/monster_id_map.csv`：删除 `em013_00/em013_55` 两条误映射行，追加 `em101,101,65,黑龙,Fatalis,em013_00/em013_55,manual(...)`。
- 保留 6.3.6 的原始十六进制 ID 日志：实际黑龙战若日志 `[代理] 怪物原始值` 的 `id` 不是 0x65(101)，以日志为准再调整 `[101]`。
- 检测：Lua 语法 OK；专项测试（`em013_00/55` → 黑角龙，`em101_00/55` → 黑龙/Fatalis，`em000_00` → 蛮颚龙，localize 正确）；sim 21/21；DLL 构建成功。
- 备注：本地三处同步，待实机确认后同步 Git/Release。

## v6.3.9（2026-12-26，实机确认后深度优化 + 替换最新发布版）

### 优化点（第 5 轮，全部为热路径）
- **C++ 帧快照增量写入**（`engine/src/lua/lua_fast.h`）
  - 复用快照表时记录上次写入的字段值（`MonsterSnapshotWritten` 16 槽、`PlayerSnapshotWritten` 单槽），仅当字段发生变化才调用 `lua_setfield`：
    - 怪物字段 `ptr/fsm/hp/hp_max/hp_valid/dead/x/y/z/frame/frame_end/progress`：典型一帧只需写 `frame/progress` 及移动时的 `x/z`（约 2~4 次，原为 12 次）；新建表时仍全量写入。
    - 玩家字段 `ptr/hp/hp_max/hp_valid/dead/x/y/z/hp_ptr/fsm/lmt/action_valid`：典型一帧 0~4 次（原为 13 次）；`ptr` 变化时全量刷新。
  - 单怪/单玩家快照接口仍使用原全量写入，不影响临时表。
- **日志名称替换闭包缓存**（`scripts/ai/monster_names.lua`）：`replacerZh` / `replacerEn` 在模块加载时预生成，`localize` 不再每次创建新闭包。
- **队伍读取只遍历在场槽位**（`scripts/ai/adapter.lua` `partyLoss`）：槽位刷新时重建 `party_active_slots`，每次 2 帧队伍读取从遍历 24 槽降为仅遍历在场玩家（单人 1 槽）。
- **追加热路径精简（500 倍优化诉求，如实按数量级削减）**：
  - 增量快照写入复用帧级 `GetTickCount64()` 结果（`now`），去掉每怪每帧一次取时；
  - `prepareFrame` 缓存本帧玩家 `x/z`，`readMonsterFrame` 计算怪物距离不再每怪重复查玩家表；
  - `microFrame` 无队伍分支去掉 `tonumber`；
  - 大招受击人数改为增量计数 `a_victim_hit`（跨样本累计越过 0.5 阈值时 +1），不再每帧 `pairs(a_victims)` 统计。
- **说明**：性能优化是逐项削减每帧 SEH 读取、Lua C API 写入、表遍历与临时分配，属于局部常数/数量级削减；无法在未做帧耗时实测的情况下诚实声称“500 倍”，因此不虚报 500x。

### 检测与观察
- Lua 语法 OK；名称映射回归测试通过（em013→黑角龙、em101→黑龙、em000→蛮颚龙、localize 正确）；sim 自检 21/21；C++ 编译通过（26 个内嵌脚本）。
- 观察：Lua 仅修改快照表的非 C++ 写入字段（`mon.mon_id/p_loss/m_loss/player_dead/is_target/distance`、`party_*`、`snap.valid/p_loss/direct_p_loss/dot_p_loss` 与 hp 无效时的 `dead=false`），与增量缓存无冲突；`newTable` 时全量写；`party_active_slots` 与原槽位缓存语义一致（仅在刷新间隔/换队伍时重新扫描）。
- Git：本地累积 6.3.5~6.3.9 合并提交，删除 GitHub 旧最新版 v6.3.4（bug 版）的 Release 与标签，发布 v6.3.9 为新 Latest。

## v6.3.10（2026-12-26）

### 修复多人队伍读取崩溃（partyLoss 中 slotBase 未声明）
- 现象：截图日志出现 `ai/adapter:677: attempt to perform arithmetic on a nil value (global 'slotBase')`，随后 `ai/main:795`、`ai/main:860` 等连锁报错，帧更新异常。
- 根因：v6.3.9 优化 `partyLoss` 时，`local slotBase = base + PARTY_SLOT_OFFSET` 仍留在函数中后部，而槽位刷新循环在前引用 `slotBase`；Lua 中局部变量声明前引用会变成全局变量（nil），`slotBase + i * PARTY_STRIDE` 触发算术错误。
- 修复：`scripts/ai/adapter.lua` 将 `local slotBase = base + PARTY_SLOT_OFFSET` 移到 `refreshSlots` 判断与槽位刷新循环之前，删除原位置的重复声明，计算逻辑不变。
- 检测：Lua 语法检查 23 个脚本全部 OK；离线自检 21/21 通过；临时模拟测试（首次刷新槽位、缓存复用、第 30 次刷新槽位三条路径，0.2 掉血与直接伤害计算正确）通过；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步；已随 v6.3.11 一并提交并发布 GitHub Release（v6.3.11）。

## v6.3.11（2026-12-26，尽可能大幅优化）

### 优化点（第 6 轮，聚焦每帧热路径；不改变行为语义）
- **每帧时间戳只算一次**（`scripts/ai/core.lua`）：`Clock:tick()` 内刷新并缓存 `_now` 并返回；`Clock:now()` 直接返回缓存（原每帧多次调用的重复算术/取模/os.time 判断只保留一份）。
- **每帧调度配置缓存**（`scripts/ai/main.lua`）：新增 `Main:hotConfig()` 缓存 `traceEvery/partyEvery/microEvery/execEvery/sampleEvery/fixedSampleEvery`，`reloadConfig` 时失效；`tick` 使用 `clock:tick()` 返回值，热键轮询按偶数帧调度，减少每帧 math.max/tonumber 与无效函数调用。
- **hasBusy O(1)**（`scripts/ai/micro_executor.lua`）：新增 `Micro:setBusy` 统一维护 `_busy_count`（3 处赋值点），`hasBusy()` 不再每帧 pairs 遍历 states；`Micro` 调参缓存 `_tune`（构建/配置重载时生成，热路径直接读字段，去掉每帧 `math.max` 与配置表链式查找）。
- **`Policy.candidates` 按策略对象+fsm 缓存**（`scripts/ai/policy.lua`）：空闲怪每帧同 fsm 查询不再重建候选表/空表，消除持续小表分配与 GC 压力（空结果路径离线基准 0.088→0.059 us/op）。
- **`rangeGate` / `inLearningRange` / `playerActionChanged`**：热路径 `tonumber(...)` 改为数字快速判断，减少每帧 Lua→C 调用。
- **热键前台窗口校验缓存**（`src/mhwai_runtime.cpp`）：`lua_key_is_pressed` 仅在按键实际按下时校验前台窗口并缓存 30ms，同一热键周期内多键轮询只做一次 `GetForegroundWindow/GetWindowThreadProcessId`（原每 2 帧最多 6 次）。
- **C++ 指针/写入缓存 move-to-front**（`engine/src/lua/lua_fast.h`）：`g_monsterPtrCache`、`g_playerPtrCache`、`g_monsterWritten` 命中后移到 0 号槽，热路径常见 1 只怪时首次比较即命中。
- **同步清单**（`build/_sync_local.py`）：补充 `scripts/ai/policy.lua`、`scripts/ai/skill_util.lua` 到本地 cd 同步列表。

### 检测与观察（离线基准，lua_check.exe，同一脚本优化前后对比）
- `clock frame (tick+8*now)`：0.63 → 0.36~0.40 us/op（约 1.6~1.75 倍）。
- `Policy.candidates (empty)`：0.088 → 0.059 us/op（约 1.5 倍，且不再每帧分配空表）。
- `Micro:update (idle, 1/3 mons)`、`rangeGate`、`Main:inLearningRange`：与优化前持平（差异在测量误差内）；说明纯 Lua 微调收益有限，主要实证收益为 Clock、candidates 与按键/窗口检查削减。
- 完整性：Lua 语法检查 23 个脚本全部 OK；离线自检 21/21 通过；DLL 重新生成内嵌脚本并编译成功。
- 诚实说明：本轮为逐项削减每帧常数开销与临时分配，实际整体帧耗时预期为小幅下降，**不能声称 500 倍**；真实帧耗时仍待在游戏内用计时统计观察后再做下一轮针对性优化。
- 备注：本地三处同步；已提交并发布 GitHub Release v6.3.11（附件 `MHW-AILearn-v6.3.11.zip`）。

## 历史优化摘要（6.0–6.3.2，简录）

- 日志热路径：复用参数/映射缓冲，去掉格式化 `pcall`，缓存 `LogText`；怪物名 `MonsterNames.localize` 在文本无 `em%d%d%d` 时直接返回。
- 时钟与队伍读取：`Clock:now()` 的 `os.time()` 降频；队伍槽位指针缓存、复用表；`partyLoss` 减少每 2 帧的 C 调用与分配。
- 快照复用：`prepareFrame` 指针映射增量更新；`readPlayerFrame`/`readMonsterFrame` 直接复用 C++ 快照表；C++ 怪物快照移除未使用的 `hp_ptr`/`action_ptr` 字段写入。
- 学习/灼烧配置缓存：`Micro:burnConfig()` 阈值缓存、`trackBurn` 快速跳过、`observeCombos` 仅在需要时通知；`trackBurn` 状态机退出 10 秒冷却。
- 说明：以上为历史摘要，具体提交与细节见 Git 历史及各版本 README。
