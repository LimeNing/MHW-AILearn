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

## v6.3.12（2026-12-26）

### 行为与界面调整（4 项）
- **F12 迭代模式提示**（`scripts/ai/main.lua`、`scripts/ai/log_en.lua`）：`fixed`（迭代出招）模式下按 F12 不再切换连招/单招，日志输出“当前模式状态：%s；迭代模式下请先按 Home 关闭代理，再进行切换模式”（含英文翻译）；原生学习模式下 F12 仍正常切换。
- **据点/营地 4 张地图全功能静默**（`scripts/ai/main.lua`、`scripts/ai/adapter.lua`）：`config.town_maps`（301/302/305/306）内 tick 完成地图检测后直接返回，除地图检测唤醒外不执行热键、采样、单招/连招、飞行追踪、寄存器探测与任何学习/代理，也不输出日志；进入静默时仅做内存清理（关闭学习、清空延迟开关与运行缓存、重置 micro/executor/flying_trace、记录 last_map），不写盘；静默中每 6 帧强制刷新地图 ID，离开据点地图后唤醒并走原有非营地换图自动化流程；普通地图每 30 帧强制刷新一次地图以便及时检测进入据点。`Adapter:mapId(force)` 新增强制刷新参数。
- **单招代理 0.8s → 1.2s**（`scripts/ai/config.lua`、`scripts/ai/micro_executor.lua`）：`micro_read_delay` 0.8 → 1.2 秒（接管写入 B 后延迟读取动作变化的时长，即单招代理的读取冷却），两处默认回退同步为 1.2。
- **复读概率按血量阶段分组**（`scripts/ai/config.lua`、`scripts/ai/micro_executor.lua`）：将原 `micro_repeat_chance=0.6 / step=0.2` 替换为 `micro_repeat_chance_high=0.30 / step_high=0.10`（高血前两档 benevolent/wounded，血量 >55%）与 `micro_repeat_chance_low=0.45 / step_low=0.15`（低血后两档 low_hp/critical，血量 <=55%）；`repeatOrRelease` 按 `phaseOf(mon)` 选择基础概率与每次递减量，概率降到 0 停止复读。

### 检测结果
- Lua 语法检查 23 脚本通过；离线自检 21/21 通过；临时模拟测试通过：配置值、复读概率（高血 rc=0/1/2 → 0.30/0.20/0.10；低血 rc=0/1/2 → 0.45/0.30/0.15；rc=3 不触发）、营地静默进入/刷新/离开唤醒、F12 fixed 拦截提示与 learning 正常切换。
- 重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步；按用户要求暂不提交 Git/Release。

## v6.3.13（2026-12-26）

### A 招式方向权重（前/后两个方向，仿攻击/待机权重）
- 方向分区（`scripts/ai/adapter.lua` `directionOf`）：前方 [20,160)、后方 [210,310)；其余区间保留为左右（仅日志显示，不参与方向权重）；20° 边界加浮点容差避免误判为左侧。
- 配置（`scripts/ai/config.lua`）：`micro_a_front_cap=51`、`micro_a_back_cap=50`（前方 0-51 / 后方 0-50，默认 0）、`micro_a_dir_step=1`、`micro_a_dir_weight_gate=true`、`micro_a_dir_min_samples=5`、`micro_a_dir_ratio_threshold=0.5`、`micro_a_dir_unknown_allow=false`、`micro_a_dir_weight_bonus=0.15`。
- 存储与逻辑（`scripts/ai/micro_pool.lua`）：每个 A 新增 `a_front`/`a_back` 两个权重计数（仿 `a_damage`/`a_idle`）；`Pool:load` 初始化并裁剪超限值；新增 `aDirCounts`、`addADirWeight`、`aDirAllowed`、`aDirBias`；伤害数据异常重判时同步清零方向权重。
- 累计：`Main:recordObservedState`（观察段 A→B 结算，按段内玩家方向 `s.ctx.direction`）与 `Micro:trackTransition`（fixed 模式 A 切换时按当前方向）给对应方向权重 +1；只累计前/后，左右与无方向不累计。
- 使用（`scripts/ai/micro_executor.lua`）：`Micro:update` 与 `Micro:bridge` 在攻击/待机白名单门后增加方向权重门（当前玩家前/后方向对应权重占比达标才允许代理，样本不足按 `micro_a_dir_unknown_allow=false` 保守处理，左右/无方向放行）；`Micro:update` 的代理随机概率按 `aDirBias * micro_a_dir_weight_bonus` 做模糊出招加权（clamp 0..1）；新增跳过诊断日志与英文翻译（`scripts/ai/log_en.lua`）。
- 说明：攻击/待机权重逻辑保持原样（未改为单值）；旧 `entry.dir_weights` 记录保留。
- 检测：Lua 语法检查通过；离线自检 21/21；临时测试通过（配置值、方向权重默认 0/0、左右不累计、前/后上限 51/50 与重载裁剪、样本不足/方向比例门控、偏置 ±1/0、角度边界 20/160/210/310°）。重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git（按用户要求）。

## v6.3.14（2026-12-26）

### 51/50 成对权重概念统一（按用户确认的归属）
- 方向权重（`scripts/ai/config.lua`、`scripts/ai/micro_pool.lua`）：改为 **后方 51 / 前方 50**（`micro_a_back_cap=51`、`micro_a_front_cap=50`）；保持既有方向权重门 + `aDirBias` 软加权（门控+软加权，现状）。
- A 攻击/待机权重：**攻击 51 / 待机 50**（`micro_a_damage_cap=51`、`micro_a_idle_cap=50`）；不加模糊边界，白名单门原逻辑不变；步长保持（攻击 +4、待机 +1）。
- 飞行白名单（`scripts/ai/flying_whitelist.lua`）：由“单值 0~100 权重 + air/ground 样本比例”改为成对权重 **飞行 0–51 / 地面 0–50**（`flying_whitelist_air_cap=51`、`flying_whitelist_ground_cap=50`，移除 `flying_whitelist_max_weight`）；每次空中/地面判定给对应权重 +step；门控：飞行权重>0、样本（飞行+地面权重）>=min_samples、飞行占比>=air_ratio，无模糊边界；旧存档（air/ground 计数或单值 weight）自动迁移并裁剪到 51/50；重载参数时也裁剪超限值；保存/日志/英文翻译同步更新（`air_weight`/`ground_weight`）。
- 善良权重 `kind_weight`：保持标签用途（0–51 单值，善良阶段参考权重，恶意阶段作为模糊边界但以当前阶段代理为主），不改为 51/50 成对。
- 过渡动作池 hits/no_hits：不改。

### 代码去重（WeightPair 统一工具）
- 新增 `scripts/ai/weight_pair.lua`：统一封装成对权重的读取、累加封顶（bump）、整表裁剪（clampAll）、比例门控（allowed）与模糊偏置（bias）。
- `scripts/ai/micro_pool.lua`：攻击/待机与方向前/后四张权重表统一由 `PAIR_FIELD_CAPS` + `WeightPair` 初始化、裁剪、累加、门控；删除重复的 `addADamage/addAIdle/addADirWeight` 累加与 `aAllowed/aDirAllowed` 比例计算代码；`noteHitDamage` 清零四个权重改为循环。
- `scripts/ai/flying_whitelist.lua`：飞行/地面权重迁移/裁剪/累加/比例门控改用 `WeightPair`（`get`/`clamp`/`bump`/`allowed`）。
- `scripts/ai/micro_executor.lua`：新增 `Micro:noteADirWeight(mon, a_fsm, direction, pool)` 统一方向权重累计（替代 trackTransition/bridge 两处重复的选池+累计）；新增 `Micro:checkAGates(pool, mon_id, a_fsm, direction)` 统一攻击/待机门 + 方向门检查（替代 update/bridge 两处重复门控）；update 日志按失败门类型分别输出。
- `build/_sync_local.py`：同步清单补充 `scripts/ai/weight_pair.lua`。
- 检测：重构后行为不变；全量 Lua 语法检查通过；离线自检 21/21；专项回归测试通过（WeightPair 基础、配置上限、Pool 成对权重/门控/偏置、飞行白名单 51/50 上限/比例门/日志参数/旧档迁移、Micro 门控与方向累计）；重新生成内嵌脚本（27 个脚本）并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.15（2026-12-26）

### 代码去重与结构优化（第 3 轮，行为不变）
- `scripts/ai/main.lua`：`partyLossForMicro` / `partyLossForSample` 合并为公共 `Main:partyLossTake(accField, directField, resetAll)`，两个消费者保留为薄封装（采样非 tick 帧仍清零四个累计字段）；`recordObservedState` 的方向权重累计改走 `self.micro:addDirWeight(...)`。
- `scripts/ai/micro_executor.lua`：新增 `Micro:poolForMon(mon)` 统一 `pickPool(flyingNow, distanceOf)` 选池口径（替换 trackTransition/settleTransition 两处重复及 noteADirWeight 内重复）；方向权重累计拆分为 `Micro:addDirWeight(pool, mon, a_fsm, direction)`（核心）与 `Micro:noteADirWeight(...)`（选池封装），`Main` 与 `Micro` 共用核心。
- `scripts/ai/skill_util.lua`：`isForbidden` / `isForbiddenTHK` / `isBlockedB` 共用内部 `forbiddenIn(config, fsm, field)`，删除重复的禁招判断。
- `scripts/ai/flying_whitelist.lua`：`airCap` / `groundCap` 共用 `_capOf(configKey, default)`。
- `scripts/ai/micro_pool.lua`：新增 `Pool:_ensureEntry(data, mon_id, a_fsm, b_fsm, dist)` 统一条目创建/复用（observe 与 addKindWeight 共用），删除两处重复的条目初始化字面量；`addKindWeight` 权重增减改用 `WeightPair.bump`（范围 0..51 不变）。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时回归测试通过（SkillUtil 禁招、partyLossTake 两消费者各分支与清零语义、Micro 池选择/方向累计、FlyingWhitelist cap 回退、Pool _ensureEntry 复用与 addKindWeight ±/上限/下限）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.16（2026-12-26）

### 权重封顶后各自独立解除对应门控与模糊边界
- 确认攻击/待机权重已为 51/50（v6.3.14）；本次新增“封顶解除”逻辑：两组权重**各自独立**解除对应门控，不要求两组同时封顶。
  - 攻击/待机权重：攻击 51 与待机 50 **都达到上限** → 解除攻击/待机门控（攻击/待机无模糊边界）。
  - 方向权重：前方 50 与后方 51 **都达到上限** → 解除方向门控与方向模糊边界（此时大概率原地范围技能）。
- `scripts/ai/weight_pair.lua`：新增 `capped(value, cap)`、`bothCapped(a, b, capA, capB)`（两侧都达到各自上限才视为该组封顶）。
- `scripts/ai/micro_pool.lua`：新增 `Pool:aAttackCapped(mon_id, a_fsm)`（攻51+待50）与 `Pool:aDirCapped(mon_id, a_fsm)`（前50+后51）。
- `scripts/ai/micro_executor.lua`：`Micro:checkAGates` 分别判定两组封顶并只跳过对应门控，返回 `ok, failGate, dirReleased`；`Micro:update` 仅在 `dirReleased` 为真时取消 `aDirBias * micro_a_dir_weight_bonus` 方向模糊加权；`Micro:bridge` 共用 `checkAGates` 同步生效。
- 同版本补充去重：`Pool:aCappedGates` 一次读取两组封顶状态（配置与默认值统一取自 `PAIR_FIELD_CAPS` 索引表），`aAttackCapped`/`aDirCapped` 保留为薄封装，`Micro:checkAGates` 只读取一次封顶状态。
- 检测：全量语法检查通过；离线自检 21/21；临时测试通过（bothCapped 两侧都满/仅一侧满、aAttackCapped 仅攻击满不解除/攻51+待50解除、aDirCapped 仅后满不解除/前50+后51解除/仅前满不解除、两组互不影响、checkAGates 各组合与配置关闭分支、aCappedGates 一次读取与薄封装一致性）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.17（2026-12-26）

### 深度优化（每帧热路径 + 结构去重）
- `scripts/ai/core.lua`：`Clock:tick` 内联时间刷新（去掉 `_refreshNow` 单独方法调用），每帧仍只计算一次时间戳。
- `scripts/ai/main.lua`：
  - `hotConfig()` 在 `doBoot`/`reloadConfig` 末尾预构建，`tick` 直接读 `self._hot`，省每帧一次方法调用。
  - `townSilentTick` 非刷新帧直接读缓存 `adapter.map_id`，不再每帧调用 `adapter:mapId()`（每 30 帧仍强制刷新；静默中每 6 帧强制刷新不变）。
  - 新增 `Main:readFrameMonsters(snaps, needProgress, dst)`：统一 `microFrame`/`executorFrame` 的怪物读取循环并同时选出最近存活 target，删除两处重复循环与第二次 target 遍历，复用数组截断逻辑保持不变。
- 同版本前序去重：`Pool:aCappedGates` 一次读取两组封顶状态（配置与默认值统一取自 `PAIR_FIELD_CAPS` 索引表，`aAttackCapped`/`aDirCapped` 为薄封装，`Micro:checkAGates` 只读取一次）；`WeightPair.bothCapped`；此前各轮 `WeightPair`、`checkAGates`、`noteADirWeight`、`partyLossTake`、`poolForMon`、`forbiddenIn`、`_ensureEntry` 等统一工具保持生效。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时回归测试通过（`Clock:tick` 返回值/单调/now 缓存；`readFrameMonsters` 透传进度参数、跳过空 mon_id/nil、数组截断、最近存活 target、全 dead 回退 dst[1]、n=0；`townSilentTick` 非刷新帧不调 mapId、30 帧强制刷新并进入静默、静默中非 6 帧不读地图；`aCappedGates` 双满/单组满与 `checkAGates` 独立解除）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.18（2026-12-26）

### 范围技能加权 + 善良/恶意竞速标签
- **范围技能**：方向权重前方 50/后方 51 都封顶（解除前后门）的招式视为范围技能。`scripts/ai/micro_executor.lua` 新增 `Micro:rangeSkillBonus(mon, context, dirReleased)`：玩家不在前/后方位（左右或未知方向）且距离 ≤ `micro_a_aoe_distance`（默认 1000）时，代理概率额外 + `micro_a_aoe_weight_bonus`（默认 0.15），补足左右方位代理空缺；前后方向正常可代理、不额外加成。配置新增 `micro_a_aoe_distance=1000`、`micro_a_aoe_weight_bonus=0.15`。
- **善良/恶意竞速（A 招式级）**：`data.a_good`（善良权重，命中但无直接伤害 +2/次，上限 51）、`data.a_evil`（恶意权重，造成直接伤害 +1/次，上限 50）；先封顶者决定该 A 的正式标签 `a_kind_tag`（`good` 善良招式 / `evil` 恶意招式），同步到该 A 下所有 A→B 条目（`kind_tag`/`kind_good`/`kind_evil`），新建条目自动继承；标签获得后不再累加，并退出门控（攻击/待机门与方向门均放行；方向模糊边界仍按方向封顶判定）。配置替换：`micro_kind_hit_step`/`micro_kind_damage_step`/`micro_kind_weight_cap` → `micro_kind_good_step=2`/`micro_kind_evil_step=1`/`micro_kind_good_cap=51`/`micro_kind_evil_cap=50`；`DECAY_FIELDS` 移除 `kind_weight`（竞速权重不衰减）。
- **未封顶临时标签**：尚未获得正式标签时，按当前 `kind_good`/`kind_evil` 权重比例（高者倾向、强度 = 高者/(两者之和)）作为临时标签参与阶段评分；封顶后强度固定为 1。仍按 51/50 的竞速权重正常区分善良/恶意招式，临时标签不解除门控。
- **阶段选招**：善良阶段优先善良标签（+`micro_kind_weight`=1.0），恶意标签模糊加权 +`micro_kind_evil_cross_weight`=0.3；恶意阶段优先恶意标签（+1.0），善良标签模糊加权 +`micro_kind_cross_weight`=0.6；临时标签按上述强度缩放。评分中移除旧连续 kind 项与 `micro_damage_kind_penalty` 的 kind 惩罚，善良阶段 missRate 与零伤率同口径。
- **日志**：善良/恶意权重累加与竞速封顶日志（含当前权重与标签），`log_en.lua` 同步英文映射。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（配置、善良先到 51 标 good、恶意先到 50 标 evil、标签同步/新条目继承/标签后不再累加、临时标签权重与不解除门控、标签退出门控、标签+方向双封顶 dirReleased、范围加成各方位与 0/1000/1001 边界、阶段选招分布 goodInGood=0.718 evilInEvil=0.613 goodTempInGood=0.666 evilTempInEvil=0.642）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.19（2026-12-26）

### 深度优化（避免无效写盘 + 热重载裁剪 + 队伍读取）
- `scripts/ai/micro_pool.lua`：
  - `Pool:addKindWeight` 竞速锁定（已有正式标签）后直接短路返回：不再累加、同步条目、标记 `dirty`/`version`、打印日志，避免标签招式后续每次命中/伤害事件产生无效写盘与遍历。
  - 新增 `KIND_CAP_FIELDS`（`a_good` 上限 `micro_kind_good_cap=51`、`a_evil` 上限 `micro_kind_evil_cap=50`）与统一 `clampWeightFields(pool, data, specs)`；`Pool:load` 与 `Pool:setConfig` 共用，删除 load 中重复循环。
  - 增强配置热重载 F9：`Pool:setConfig` 按新上限重新裁剪已缓存数据的成对权重与善良/恶意竞速权重（有变化则置 `dirty`），无需重建缓存。
- `scripts/ai/adapter.lua`：
  - 新增 `Adapter:_partyBase(tick)`：队伍基址每 30 次调用刷新一次（与槽位刷新同节拍），无效时仍每次重读以尽快发现队伍；`Adapter:partyLoss` 复用 tick 计算（去除重复自增），每帧省去 `readPtr64(PARTY_BASE)` 的 2 次内存读。
  - 修正过时注释（“每 2 帧调用” → 复用临时表）。
- `scripts/ai/micro_executor.lua`：更新竞速权重函数注释。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（竞速锁定后 `version`/`dirty` 不变、权重不变、日志不增；竞速进行中仍标 `dirty`；`setConfig` 裁剪 `a_damage` 51→10、`a_good` 20→10 且 `dirty`；新加载数据同样按新上限裁剪；`_partyBase` 缓存命中返回缓存、无内存接口安全降级）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.20（2026-12-26）

### 全代码优化第一阶段（C++ 快照热路径 + 距离下沉）
- `engine/src/lua/lua_fast.h`：
  - `System_Fast_GetFrameSnapshot` 的快照缓存改为 lightuserdata 键 + 数组下标访问（`PushRegistryPointerTable` / `GetArrayTable`，`rawgeti/rawseti`），替代每帧 5 次注册表/子表字符串查找；`data.player` 与 `data.monsters` 字段保持原接口不变。
  - `MonsterSnapshot` / `MonsterSnapshotWritten` 新增 `distance`：`GetFrameSnapshot` 内按同帧玩家坐标用 `std::sqrt` 计算 2D 距离并增量写入怪快照表（`distance` 字段仅在变化时写）；Lua 每帧每怪的 `math.sqrt` 与坐标差计算下沉到 C++。
  - 新增 `PerfNow`（`QueryPerformanceCounter` 秒级高精度计时）并注册，为实机每帧/分段性能采样提供计时支点。
- `scripts/ai/adapter.lua`：`readMonsterFrame` 快照路径直接使用 `mon.distance`（C++ 已算），仅当缺失/为 0 时回退 Lua 计算；`px/pz` 取用移到回退与慢路径（每帧每怪省去 `fast_frame_px/pz` 读取与 `math.sqrt`）；慢路径逻辑不变。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时距离测试通过（C++ distance 直用；distance=0 时回退 Lua 计算）；重新生成内嵌脚本并编译 DLL 成功。
- 说明：500 倍目标需继续把每帧 Lua 状态机链路（`Micro:update`/`trackTransition` 等）整体下沉 C++ 或事件驱动，并在游戏内用 `PerfNow` 建立实测基线（当前无实机每帧耗时基线，不宣称倍数）。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.21（2026-12-26）

### 全代码优化第二阶段（热键批量 C++ + 实机性能计时）
- `src/mhwai_runtime.cpp`：
  - 抽取共享热键读取 `CheckKeyPressedShared(key)`（`GetKeyState` + 前台窗口 30ms 缓存）。
  - 新增 `lua_keys_mask` 并注册 `MHW_AILearn_CheckKeysMask`：一次 C++ 调用读取多个 VK，按参数顺序返回多个布尔；`Main:hotkeys` 每 2 帧由 5 次跨语言调用降为 1 次（平均每帧 2.5 → 0.5 次）。
- `scripts/ai/main.lua`：
  - 新增 `rawKeyCheckMask` 探测与 `Main:keyEdge` 批量上沿检测；`hotkeys` 批量读取，缺少批量接口时回退逐个 `edge`。
  - `Main:tick` 拆为 `tickInner` + 可选计时包装；新增 `Main:perfRecord(dt)`：开启时累计每帧耗时，每 `perf_log_interval` 帧输出 `[性能]` 平均/峰值（µs）；`_perfEnabled` 由 `perf_log_enabled` + `PerfNow` 决定，默认关闭（关闭时不调用 `PerfNow`）。
  - `doBoot` / `reloadConfig` 更新计时开关与间隔。
- `scripts/ai/config.lua`：新增 `perf_log_enabled=false`、`perf_log_interval=600`。
- `scripts/ai/log_en.lua`：新增 `[性能]` 英文映射。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（`keyEdge` 上沿/槽位独立；`perfRecord` 平均/峰值/日志参数/周期重置）；重新生成内嵌脚本并编译 DLL 成功。
- 说明：性能统计默认关闭；需要实机基线时在 config 设 `perf_log_enabled=true`，日志会输出每帧平均/峰值 µs，作为后续每帧 Lua 状态机 C++ 化的量化对比依据。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.22（2026-12-26）

### 实机性能基线：默认开启每帧计时
- `scripts/ai/config.lua`：`perf_log_enabled` 默认由 `false` 改为 `true`；`Main:tick` 每帧计时，每 `perf_log_interval`（600 帧，约 10 秒@60fps）在日志输出一条 `[性能] 每帧平均 xx µs | 峰值 xx µs | 样本 600 帧`。
- 如需关闭：把 `perf_log_enabled` 改回 `false`（关闭时不调用 `PerfNow`，仅多一层 `tickInner` 调用）。
- 备注：本地三处同步；游戏若正在运行，需退出游戏覆盖新 DLL 后重启才生效。暂不提交 Git。

## v6.3.23（2026-12-26）

### 地形高度差门 + 飞行白名单怪物白名单门控
- **高度差门**（按怪、滞回，指标 = `mon.y - player.y`）：
  - `scripts/ai/flying_trace.lua`：新增 `FlyingTrace:updateAltGate(mon, player)` 与 `FlyingTrace:altGateOpen(mon)`；`update` 开头（先于距离门）更新高度差门。高度差 `> 1000` 或 `< -800` 关闭；关闭后仅当高度差回到 `[-100, 100]` 才解除；门状态切换在日志打印 `[飞行门] ...`。配置：`flying_alt_gate_high=1000`、`low=-800`、`open_low=-100`、`open_high=100`。
  - 门关闭时：`FlyingTrace:record` 不写飞行白名单学习；`Main:isFlyingMonster` 直接返回 false（不判飞行）；`Micro:update` 入口清该怪观察/窗口并返回（不学习不代理，含非飞行招式）；`Micro:bridge` 返回 nil；`Main:sample` 跳过该怪学习（`miner:observe`/`observeCombos`）并丢弃未结算观察段；`Main:executorFrame` 调用 `executor:abort(mon.ptr, "altitude_gate", now)` 不再代理；`log_text.lua` 新增 `altitude_gate` 中英文原因。
- **飞行白名单怪物白名单门控**：
  - `scripts/ai/flying_whitelist.lua`：新增 `FlyingWhitelist:isMonsterAllowed(mon_id)`（支持完整 `mon_id` 如 `em001_00` 或种类前缀 `em001`）；`observe`/`isWhitelisted`/`getWhitelist`/`tick` 均加门控，不在列表的怪物不再学习飞行白名单、灰区不判定。
  - `scripts/ai/config.lua`：新增 `flying_monster_whitelist = {}`（待用户审核飞行怪物名单后填入；当前为空 → 飞行白名单学习暂停，飞行判定仅按 dy 阈值）。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（高度差门各阈值/滞回/记录门控/未知怪默认开门；怪物白名单前缀与完整匹配、空表不学习；`Micro:update`/`Micro:bridge`/`Main:isFlyingMonster` 门控）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.24（2026-12-26）

### 飞行怪物白名单写入（用户审核）
- `scripts/ai/config.lua`：`flying_monster_whitelist` 按用户审核结果写入 23 项（mon_id 种类前缀 emNNN）：
  - 火龙 em001、雌火龙 em009、樱火龙 em010、苍火龙 em011、钢龙 em016、炎妃龙 em017、炎王龙 em018、冥灯龙 em026、浮空龙 em031、风漂龙 em032、爆鳞龙 em039、煌黑龙 em050（用户提供 em050_00）、浮眠龙 em072、霜翼风漂龙 em073、红莲爆鳞龙 em076、冰呪龙 em079、溟波龙 em080、金火龙 em088、银火龙 em089、黑狼鸟 em090、冥赤龙 em097、战痕黑狼鸟 em099、黑龙 em101。
  - 按用户审核移除（不列入）：毒妖鸟 em024、水妖鸟 em069、迅龙 em062、飞雷龙 em030、痹毒龙 em071、冰牙龙 em063、霜刃冰牙龙 em042（Em0042_5）——空中吐弹/简单飞扑类不列入飞行白名单。
- 效果：仅白名单内怪物进行飞行白名单学习与灰区判定；其余怪物不学习飞行白名单。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（白名单 23 项计数、允许项/移除项、`em050_00` 允许、`observe` 对非白名单怪不学习）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.25（2026-12-26）

### 煌黑龙/霜刃冰牙龙怪物 ID 修正与中文映射补齐
- 回顾结论：项目日志 `mon_id = em{in-game id}_{sub}`（`adapter:monsterId` 读 `ptr+0x12280` / `0x12288`），与解包 EM 编号不同（见 `MHW-MonsterAI-Leviathon/README.md`：解包 `em100_00` 的 gameID 为 0=蛮颚龙）；poedb 怪物表确认：解包 `em050_00` = 煌黑龙但 in-game id = **87**；解包 `em042_05` = 霜刃冰牙龙但 in-game id = **100**；不存在“em 编号减 4”的固定规则。
- 项目怪物表缺号 `em087`、`em100`（两个中文映射未校准）：
  - `scripts/ai/monster_names.lua`：新增 `[87] = {"煌黑龙","Alatreon","em050_00"}`、`[100] = {"霜刃冰牙龙","Frostfang Barioth","em042_05"}`。
  - `scripts/data/monster_id_map.csv`：新增 `em087,87,57,煌黑龙,Alatreon,em050_00,Monsters(boss)` 与 `em100,100,64,霜刃冰牙龙,Frostfang Barioth,em042_05,Monsters(boss)`。
- 飞行怪物白名单修正：煌黑龙由 `em050` 改为 **`em087`**（in-game id 87）；霜刃冰牙龙 `em100` 按用户审核不列入飞行白名单；白名单仍 23 项。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（`em087_00`→煌黑龙/Alatreon、`em100_05`→霜刃冰牙龙/Frostfang Barioth、em042/em050 原映射不变；白名单 23 项、em087 允许、em050/em100 不允许且不学习）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.26（2026-12-26）

### 性能计时修复（PerfNow 未注册 / 性能日志被打印开关拦截）
- 原因：`PerfNow` 只注册在 `lua_fast.h` 的 `RegisterLuaFast`，运行时 `mhwai_runtime.cpp` 的注册列表未包含 → Lua 端 `type(PerfNow) ~= "function"`，`_perfEnabled = false`，游戏日志无 `[性能]` 行；且 `[性能]` 原用 `log:info`，受 `print_enabled` / `log_level` / 限流影响。
- 修复：
  - `src/mhwai_runtime.cpp`：注册 `PerfNow`（`lua_register(L, "PerfNow", System_Fast_PerfNow)`）。
  - `scripts/ai/core.lua`：新增 `Log:perf(fmt, ...)`：不受 `print_enabled` / `log_level` / 限流影响，始终写入日志（保持中英双语映射）。
  - `scripts/ai/main.lua`：新增 `Main:applyPerfConfig(cfg)`（启动/热重载共用），设置 `_perfEnabled` / `_perfInterval` 并用 `log:perf` 打印 `[性能] 每帧计时已启用，每 N 帧输出一次` 或 `[性能] 每帧计时未启用（PerfNow 不可用）`；`perfRecord` 改用 `log:perf`。
  - `scripts/ai/log_en.lua`：新增两条性能诊断英文映射。
- 日志检查：`nativePC/plugins/MHW-AILearn.log` 18:28 的启动段无 `[性能]` 行（对应未注册问题）；日志 14:36 的 `adapter:677 slotBase` 异常属于更早版本，当前 `partyLoss` 中 `local slotBase = base + PARTY_SLOT_OFFSET` 完整，v6.3.21+ 无该错误。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（`Log:perf` 绕过 print_enabled/log_level/限流并输出英文 `[Perf]`；`applyPerfConfig` 在无 `PerfNow` 时禁用并输出诊断）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.27（2026-12-26）

### 非战斗 Boss 不加载钩子白名单 + 飞行门日志静默
- 性能实测（用户截图，v6.3.26）：低负载平均 59.69 µs / 峰值 1050.40 µs；高负载平均 156.15 / 165.01 / 165.74 µs，峰值 857.20 / 1003.80 / 899.50 µs（各 600 帧样本）。
- `scripts/ai/flying_trace.lua`：`updateAltGate` 删除门状态切换日志打印（门逻辑与状态更新保留）；移除不再使用的 `LogText` require。
- **非战斗 Boss 白名单**（`Monsters(zako)` 30 项，不加载钩子数据、不参与 AI）：
  - `src/mhwai_runtime.cpp`：新增 `IsNonCombatMonsterId(id)`；怪物构造钩子与动作兜底钩子对白名单 id 不写入 `g_monsters`（`GetAllMonster` 不返回 → Lua 不收集/追踪，飞行追踪/采样/代理/日志均不再处理）；钩子仍为函数级，回调内立即跳过。
  - `scripts/ai/config.lua`：新增 `non_combat_monster_whitelist`（30 项 em 前缀）。
  - `scripts/ai/adapter.lua`：新增 `Adapter:isNonCombatMonster(mon_id)`；`collect` 过滤白名单怪（C++ 过滤的 Lua 兜底）。
  - 名单：em002/003/005/006/008、em040–em059 中的小怪/环境物、em082–em086、em098。
- 下一步（按实测基线）：定位低负载约 60 µs 固定地板与约 1 ms 峰值来源（分段计时/GC/日志/采样/选招），继续把每帧 Lua 状态机（`Micro:update`/`trackTransition` 等）C++ 化。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（白名单 30 项与 30 个 id；`isNonCombatMonster` 行翼龙/草食龙/痹贼龙 true，火龙/煌黑/霜刃 false；飞行门状态切换不写日志）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.28（2026-12-26）

### [性能] 日志落盘 + 每帧分段计时
- 原因：`[性能]` 走 `Core.logBilingual` → `MHW_AILearn_LogBilingual` 仅显示在 F6 面板，不写 `MHW-AILearn.log`（文件里只有 `diag_log` 的启动/错误），导致离线读不到性能数值。
- `src/mhwai_runtime.cpp`：新增 `script_diag_log` 并注册 `MHW_AILearn_DiagLog`（写 `core::diag_log`，文件日志）。
- `scripts/ai/core.lua`：`Log:perf` 在输出面板的同时通过 `MHW_AILearn_DiagLog` 落盘（仅 `[性能]` 行写文件，低频，避免高频写盘）。
- `scripts/ai/main.lua`：新增 `Main:perfSegment(name, tSeg)`；`tickInner` 分段计时：`town` / `hotkeys` / `trace` / `party` / `micro` / `probe` / `sample` / `stale`；`perfRecord` 每 600 帧在总行后追加 `[性能] 分段平均 µs：town=.. hotkeys=.. ...`，并把 `_perfSeg` 重置。
- `scripts/ai/log_en.lua`：新增 `[性能] 分段平均 µs：%s` 英文映射。
- 已知实测基线（截图，v6.3.26）：低负载平均 59.69 µs / 峰值 1050.40 µs；高负载平均 156.15 / 165.01 / 165.74 µs，峰值 857.20 / 1003.80 / 899.50 µs。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（`Log:perf` 落盘且面板输出；`perfSegment` 累计与返回；`perfRecord` 分段输出 `town=500.00` 与重置）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git；下次实机测试后 `.log` 中会出现 `[性能]` 与分段行，可直接读取分析。

## v6.3.29（2026-12-26）

### 方向权重按被命中玩家方向 + 性能优化（并默认关闭性能检测）
- **方向权重（只记录被命中玩家方向；同一招前后都命中则都加）**：
  - `scripts/ai/adapter.lua`：新增 `Adapter:hitDirsOf(mon, player)`：队伍受击者（`party_victims` 中 `direct>0`）按各自坐标相对怪物方向记录 front/back；无队伍样本时回退本地受伤玩家（`p_loss/direct_p_loss>0`）；left/right/未知不计；同一招前后都命中则 front、back 都为 true。
  - `scripts/ai/micro_executor.lua`：`Micro:update` 的 B 窗口命中帧记录 `hit_dir_front/back`；`repeatOrRelease` 将命中方向写入 A（前/后各一次）并清空；新增 `flushTransitionDirs(mon, a_fsm, state)`（A 段结束写入，未命中不加）；`trackTransition` 移除“新 A 按当前玩家方向无条件累计”，改为段内命中记录 + fsm 切换 flush；`bridge` 移除无条件方向累计，改为对 A 段 flush；`startWindow` 重置 `hit_dir_*`。
  - `scripts/ai/main.lua`：采样路径 `addObserveDamage(..., player)` 记录 `hit_dir_*`；`recordObservedState` 只在命中方向存在时写方向权重（前/后各一次），不再用 `s.ctx.direction`；`observeCombos` 换段时清空 `hit_dir_*`。
- **性能优化（基于 v6.3.28 实测分段）**：
  - 实测（`MHW-AILearn.log`）：高负载平均 51–69 µs，分段 micro≈18–26、party≈9–13、trace≈7–10、hotkeys≈5–9、town≈5 µs；低负载 10–12 µs；峰值偶发约 1 ms。
  - `scripts/ai/config.lua`：`perf_log_enabled` 默认改为 **false**（按用户要求优化后关闭性能检测，关闭时无 PerfNow/分段/性能日志开销）；`hotkey_every_n_frames=4`（热键轮询 2→4 帧）；`party_every_n_frames=3`（2→3）；`flying_trace_every_n_frames=5`（3→5）。
  - `scripts/ai/main.lua`：`hotConfig` 增加 `hotkeyEvery`；hotkeys 按 `hot.hotkeyEvery` 轮询并去掉硬编码 2 帧检查；据点/营地检测改为每 30 帧（静默中每 6 帧）才调用 `townSilentTick`，其余帧仅判断 `town_silent`（省每帧方法调用）；`local hot` 提前。
  - `scripts/ai/adapter.lua`：`readPlayerFrame` 三处掉血/回血处理条件化（`delta>0` 才调 `applyDirectPlayerLoss`，`delta<0` 才调 `noteLocalHeal`）。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时测试通过（perf 默认关闭与频率；`hitDirsOf` 前后/本地/未受伤/左右；`flushTransitionDirs`；`recordObservedState` 方向写入）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.3.30（2026-12-26）

### C++ 批量队伍读取（party 热路径下沉）
- 实测基线（v6.3.28 日志）：高负载 51–69 µs（分段 micro≈18–26、party≈9–13、trace≈7–10、hotkeys≈5–9、town≈5 µs），低负载 10–12 µs，偶发峰值约 1 ms。
- `engine/src/lua/lua_fast.h`：新增 `System_Fast_ReadParty`：一次 SEH 读取 24 槽位中有效 ptr 的 `hp_ptr/hp/hp_max/hp_valid/fsm/lmt/x/z`，返回 Lua 数组；注册为 `ReadParty`。
- `src/mhwai_runtime.cpp`：注册 `MHW_AILearn_ReadParty`。
- `scripts/ai/adapter.lua`：`HAS.party` + `fastParty`；`Adapter:partyLoss` 的逐项 `read`/`readPtr`/槽位指针缓存/`freshSnap` 替换为一次批量调用，保留增量伤害、直接伤害/DoT 判定、回血、victims、seq 等全部逻辑；无 C++ 接口时返回 nil 回退本地玩家。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；`partyLoss` 无接口回退本地测试通过；C++ 编译成功。
- 备注：本地三处同步，暂不提交 Git。

## v6.6.1（2026-12-26）

### 单招代理读取延迟 2.3s（配套超时结算 2.6s）
- `scripts/ai/config.lua`：`micro_read_delay` 1.2 → **2.3**（写入 B 后延迟读取动作变化的时长，作用于该怪本次 A→B 单招代理窗口）；`micro_learn_window` 2.0 → **2.6**（超时结算；须大于 `micro_read_delay`，否则 2.0s 超时会先于 2.3s 的读取判定触发结算）。
- `scripts/ai/micro_executor.lua`：`startWindow` 与复读写入处 fallback 同步改为 `or 2.3` / `or 2.6`。
- 版本号：`core.lua`、`CMakeLists.txt`、`README.md`、`README.en.md` 统一为 **6.6.1**；本轮开始同步/提交 Git。
- 检测：全量 Lua 语法检查通过；离线自检 21/21；临时配置测试通过（read_delay=2.3、learn_window=2.6）；重新生成内嵌脚本并编译 DLL 成功。
- 备注：已同步本地三处并提交推送 GitHub。
- 后续修复（仍 6.6.1）：`System_Fast_ReadParty` 原误用 `MH::Player::PlayerBasePlot`（玩家基址符号）当队伍基址，导致 24 槽读错误内存、SEH 反复异常 → 游戏卡到约 1 秒一帧；已改为 `LuaFast::Read((uintptr_t)0x14500ECA0, base)`（与 `adapter.lua` 的 `PARTY_BASE` 一致）。

## v6.6.2（2026-12-26）

### 高伤复读延迟 3.5s + 按血量阶段递减概率（所有阶段基础 0.52）
- `scripts/ai/config.lua`：
  - `micro_repeat_chance_initial = 0.52`（所有阶段初始概率）；
  - 递减值按四阶段：`micro_repeat_step_benevolent = 0.26`（阶段1）、`wounded = 0.20`（阶段2）、`low_hp = 0.16`（阶段3）、`critical = 0.13`（阶段4）；
  - `micro_repeat_delay = 3.5`（高伤复读延迟秒数）；
  - 移除旧的 `micro_repeat_chance_high/low`、`micro_repeat_chance_step_high/low`。
- `scripts/ai/micro_executor.lua`：`repeatOrRelease` 概率公式改为 `0.52 - repeatCount * step[phase]`（概率 <0 归 0）；触发复读时不再立即写 B，而是设置 `repeat_pending`/`repeat_delay_until = now + 3.5`、释放 busy 并返回；`Micro:update` 空闲路径最前检查等待状态，到点由 `Micro:fireRepeat` 写入 B 并开启新的 B 窗口（等待期间不触发新代理/学习）；复读次数、日志与 `stats.repeats` 在真正执行时更新。
- 版本：6.6.1 → **6.6.2**（`core.lua`、`CMakeLists.txt`、`README.md`、`README.en.md`）；同步本地三处并推送 GitHub。
- 检测：全量 Lua 语法检查；离线自检 21/21；临时测试（延迟等待到点执行/等待期间不写 B、阶段递减公式、配置值）；重新生成内嵌脚本并编译 DLL。

## v6.6.3（2026-12-26）

### 异常技能（原灼烧）判定与标签 + 连招复读冷却 2s + 方向门取消
- 改名：所有用户可见“灼烧”文本/注释改为“异常”（`micro_pool:logBurn` 日志、`log_en.lua` 映射、配置注释）。
- 异常技能判定：`config.micro_burn_min_duration = 5.0`；`Micro:trackBurn` 记录首次 DoT 时间 `first_dot` 与首次 A→B 候选，只有持续伤害持续达到 5s 才 `noteBurnOnset` 贴标签；延迟二段等短时伤害不再判异常；中断超 `micro_burn_dot_hold`（3s）重置持续计时；`Main:observeCombos` 在持续伤害期间每帧通知 `trackBurn`。
- 异常技能只打标签不叠加：`burn_weight` 只记 0/1（`noteBurnOnset` / pending 归属 / 池合并均不再 +1/+2/+count 累加）；日志去掉 `+权重`。
- 连招复读冷却：`Config.repeat_cooldown = 2.0`；`Executor:advance` 复读需满足 `now >= st.repeat_ready_at`，复读后设 `repeat_ready_at = now + 2.0`。
- 方向权重：`Config.micro_a_dir_weight_gate = false`（取消前/后方向门阈值，不再因方向权重不足跳过/暂停探索）；`micro_a_dir_weight_bonus` 0.15 → 0.05（方向权重仅叠权判断前/后向技能，概率 ±0.05）；前后方向权重都封顶仍由 `aCappedGates` 判为范围技能（左右/未知方位近距离加成保留）。
- 版本 6.6.2 → 6.6.3；检测：全量 Lua 语法检查、离线自检 21/21、临时测试（5s 判定/延迟二段不判/标签 0-1/配置值/连招复读冷却）、重新生成内嵌脚本并编译 DLL。

## v6.6.4（2026-12-26）

### 范围技能：前后正常方向加权，左右/未知额外 +0.05
- `scripts/ai/config.lua`：`micro_a_aoe_weight_bonus` 0.15 → **0.05**（仅左右/未知方位且距离 ≤1000 时生效）。
- `scripts/ai/micro_executor.lua`：`Micro:update` 不再因 `dirReleased`（前后方向权重双封顶）取消方向模糊加权——前后方位始终按 `aDirBias * micro_a_dir_weight_bonus(0.05)` 正常出招；`rangeSkillBonus` 仅在左右/未知方位近距离时额外 +0.05；`dirReleased` 仅用于范围技能判断。
- 版本 6.6.3 → 6.6.4；检测：全量 Lua 语法检查、离线自检 21/21、临时测试（范围技能前后/左右加成与配置值）、重新生成内嵌脚本并编译 DLL。
- 追加修正（仍 6.6.4）：已**撤回**“方向/范围 0.05 进入选 B 权重分布”的改动（选 B 分布恢复原样，方向/范围仍只影响拦截概率）；异常标签技能保留为仅在最终出招概率上绝对 +0.03（`micro_burn_prob_bonus` 0.05→0.03，不改评分权重）。

## v6.6.5（2026-12-26）

### 修复怪物钩子失败重试导致卡顿（约 1 秒一抽帧）
- 原因：游戏日志显示启动后 `怪物构造/析构/动作兜底钩子安装失败`，`install_time_hook` 在失败期间**每秒重试一次 `safetyhook::create_inline`**（日志仅 10 秒限频），直到约 70 秒后才安装成功；失败重试本身造成游戏周期性卡顿。
- `src/mhwai_runtime.cpp`：新增 `create_monster_inline_hook(target, fn, name)`——用 `safetyhook::InlineHook::create` 的 `std::expected` 捕获失败原因（错误类型、ip）并写入 `MHW-AILearn.log`；三个怪物钩子改用它。
- 重试降频：失败重试从每秒一次改为**每 10 秒一次、最多 30 次（5 分钟）**，成功后停止（`install_time_hook` 内计数）。
- 其余保持：异常技能判定/只打标签、连招复读冷却 2s、方向门取消与 ±0.05/左右范围 +0.05、高伤复读 3.5s 延迟与四阶段递减。
- 版本 6.6.4 → 6.6.5；检测：编译通过，临时符号/语法/自检 21/21 通过。
- 追加：异常技能持续伤害判定时长 `micro_burn_min_duration` 5.0 → **8.0s**（`config.lua` 与 `micro_executor.lua` fallback/注释同步）。
- 追加深度优化（仍 6.6.5）：C++ `System_Fast_ReadParty` 槽位指针缓存（每 10 次/基址变化刷新，平时只读活跃槽位，避免每次扫 24 槽）；`Micro:trackTransition` 大招判定仅在伤害/队伍受击样本变化时计算（空闲帧跳过）；A 段/B 窗口/采样路径在当前招已同时记录前、后方向后不再重复调用 `hitDirsOf` 读四元数。
- 追加死怪静默（仍 6.6.5）：`Micro:update` 发现 `mon.dead` 或 `hp_valid && hp<=0.01` 时清理该怪 `states`/`burn_states` 并直接返回，不再每约 8 秒重复 `[单招] 暂未代理 ... 安全闸门未通过（monster_dead）`；面板原有 `monster_dead` 安全拦截逻辑保持（不代理死怪）。
- 追加营地静默联动（仍 6.6.5）：`Main:enterTownSilence`/`townSilentTick` 离开营地时调用 `Main:setTownQuiet` → C++ `MHW_AILearn_SetTownQuiet` 设置 `g_town_quiet`，营地静默期间暂停怪物钩子失败重试（不刷失败日志/不尝试安装），离开营地清零重试计时立即允许重试；启动 `init_runtime` 的首次全局钩子安装不变；C++ `install_time_hook` 重试条件加 `!g_town_quiet`。
- 追加深度优化（仍 6.6.5）：C++ 新增 `MHW_AILearn_CheckKeysEdgeMask`（一次调用返回 5 个热键按下沿，替代 Lua 5 次 `keyEdge` 方法调用），`Main:hotkeys` 优先使用；`Main:inLearningRange` 内联 `SkillUtil.rangeGate` 逻辑（每帧每怪学习范围判断省一层函数调用/参数类型判断）。

## v6.6.5 并入追加（原 6.6.6 内容并入 6.6.5 发布）

### 善良/恶意对称权重只做标签区分，不加出招权重
- `scripts/ai/micro_executor.lua`：`checkAGates` 移除 `aKindTagged` 绕过攻击/待机门与方向门的逻辑（标签不再影响门控/代理）。
- `scripts/ai/micro_pool.lua`：`pickWeighted` 移除善意/恶意阶段的标签 `tagBonus`（`micro_kind_weight`/`micro_kind_cross_weight`/`micro_kind_evil_cross_weight` 不再加入评分）；`kindBonus` 仅保留阶段内基于伤害特征的评分（零掉血/低伤/低爆发/低单次最大伤害等）；`a_kind_tag` 标签与 `a_good/a_evil` 竞速权重保留，用于区分善良/恶意招式，供不同阶段选招读取（`aKindTag`/`aKindTagged`）。
- `scripts/ai/config.lua`：旧 kind 权重配置保留兼容，注释标明不再参与评分/门控。
- 版本统一为 **6.6.5**（原 6.6.6 改动并入 6.6.5）；检测：全量 Lua 语法检查、离线自检 21/21、临时测试（aKindTagged 不再绕门）、重新生成内嵌脚本并编译 DLL。

## v6.6.6（2026-12-26）

### 营地静默仅保留地图切换 + Insert 学习 / Delete 迭代重置代理
- `scripts/ai/main.lua`：新增 `Main:campHotkeys(now)`：营地静默时仅读取 Insert（45）/Delete（46）的按下沿（`rawKeyEdgeMask` 一次 C++ 调用；无接口时回退批量 `rawKeyCheckMask`/逐键 `edge`），按一次执行一次 `handleInsert`（学习）或 `onDelete`（迭代重置代理）；其余键（Home/F5/F12）状态同步但不触发；0.7s 限频与 `last_key` 共用。
- `Main:tickInner`：营地静默分支中每 `hotkeyEvery` 帧调用 `campHotkeys`；地图切换检测（`townSilentTick`：进入每 30 帧、静默中每 6 帧刷新离开）保留；其他学习/采样/追踪/执行器全部继续静默。
- 版本 6.6.5 → 6.6.6；检测：全量 Lua 语法检查、离线自检 21/21、临时测试（campHotkeys 仅 Ins/Del 触发、按一次执行一次、限频）、重新生成内嵌脚本并编译 DLL。

### v6.6.6 追加：移除换图后延迟 2 秒自动迭代学习（Del）
- `scripts/ai/main.lua`：`Main:sample` 非营地换图时不再设置 `pendingDeleteAt = now + map_auto_delete_delay(2.0)`；`tickInner` 删除延迟自动 Insert 与延迟自动 Del（迭代学习/进入代理）两个执行块；保留换图自动学习（`autoStartLearning`，如 F5 开启）、地图检测/清空重置，以及手动 Insert（学习）/ Delete（迭代重置代理）。
- `scripts/ai/config.lua`：`map_auto_delete_delay` 0（已废弃，保留字段兼容）；`auto_proxy_learning` 注释更新。
- 仍为 6.6.6；检测：语法/离线自检 21/21、临时测试、编译通过。

### v6.6.6 追加：怪物死亡/全队累计死亡3次延迟3s迭代学习 + 营地清空内存&离开营地延迟2s Del
- 自动延迟迭代学习：`Main:updateAutoIterRules(player, monsters, now)`（`sample` 中调用）：① 代理模式（fixed）下检测到代理怪物死亡（`mon.dead` 边沿，按 ptr 去重）→ `scheduleAutoIter` 延迟 `auto_iter_delay=3.0s`；② 全部玩家累计死亡次数达到 `auto_iter_death_count=3` → 延迟 3s；`tickInner` 到点执行一次 `onDelete`（Del 迭代学习）并记日志；`resetForMapSwitch`/进入营地/非营地换图重置计数与调度。玩家死亡计数：`Adapter:partyLoss` 任一槽位 HP 从 >0.01 跌到 <=0.01 计一次（`party_death_total`，含本地玩家，C++ ReadParty 槽位）；`party_hp_enabled=false` 时回退本地 `player.dead` 边沿计数。
- 营地（4 张 `town_maps`）：进入营地/换图到营地时执行一次清空内存（`miner:flushAll` + 保存 + `resetForMapSwitch`）并强制关闭学习；不执行 `reloadConfig` 热重载；随后进入静默等待地图切换唤醒。离开营地（`townSilentTick` 检测到非据点）→ `setTownQuiet(false)` + `autoStartLearning(now)` 唤醒学习 + `pendingDeleteAt = now + map_auto_delete_delay(2.0)`；`tickInner` 到点自动 Del（有学习数据时 `onDelete` 进入代理/迭代学习）。
- 任务结束（返回营地倒计时）：当前工程无任务倒计时锚点（已检索 `Quest/quest/倒计时/countdown` 无可用符号），按用户要求**先不做**；锚点确定后再补。
- 仍 6.6.6；检测：语法/离线自检 21/21、临时测试（自动迭代规则/离开营地 2s Del/营地清空不热重载）、编译通过。
- 追加：按用户要求**移除“全部玩家累计死亡次数达到 3 次 → 延迟 3s 迭代学习”**规则（删除 `Adapter:partyLoss` 的 `party_death_total` 计数与 `updateAutoIterRules` 的死亡计数分支；`auto_iter_death_count` 置 0 保留兼容）；保留“代理怪物死亡 → 延迟 3s 迭代学习”、进入营地清空内存/强制关学习/不热重载/静默、离开营地唤醒学习后延迟 2s Del。
- 追加深度优化（仍 6.6.6）：抽取 `Main:readHotkeyEdges()` 统一读取 5 个热键按下沿（`hotkeys` 与 `campHotkeys` 去重，优先 C++ `MHW_AILearn_CheckKeysEdgeMask`）；`Main:microFrame`/`readFrameMonsters`/`executorFrame` 热循环改数值 `for` 并缓存局部 `adapter`/`micro`；`Micro:trackTransition` 缓存局部 `adapter` 并用手写比较替代 `math.max`。

### v6.6.6 追加：营地延迟 2s 静默 + 善意阶段排除过渡池技能
- 营地进入流程：`Main:prepareTownVisit(id, now)`（检测到营地/换图到营地时调用）立即执行 `miner:flushAll` + `saveAll("进入营地")` + `resetForMapSwitch()`（清空内存/强制关学习，不 `reloadConfig` 热重载）+ `resetDeathRule()`；设置 `town_pending_at = now + town_silent_delay(2.0)`，**延迟 2 秒**后才由 `tickInner` 调用 `enterTownSilence` 进入全局静默（期间保留正常日志/运行，学习已关闭、内存已清空）；`enterTownSilence` 仅切静默/暂停钩子重试/清理 pending/输出进入静默日志；静默中保留地图切换检测（`townSilentTick` 每 6 帧 `mapId(true)`）与 Ins/Del 热键；离开营地唤醒学习并延迟 2s Del。
- 善意阶段过渡技能：`Micro:bFilter` 过滤候选 B 时排除 `transition_pool:isAction(mon_id, fsm)` 的过渡动作（所有阶段均不把过渡池技能选作接续招 B），修复善意阶段打出过渡池技能的问题。
- 追加善意评分前提（仍 6.6.6）：`micro_pool.lua` 善意阶段 `kindBonus` 仅在 `hasDamage`（`entry.player_loss/max_hit/hits > 0`，即该招曾造成过伤害）时计算——“更容易被躲/命中无伤害”才加善意，从未有伤害历史的过渡/待机动作不加善意分，与过渡池自然区分；`Micro:chooseB` 起点再排除过渡池 A（`tp:isAction(mon, a_fsm)` → nil），B 已在 `bFilter` 排除（A/B 双排除）。
- 异常伤害（DoT）过滤补齐（仍 6.6.6）：`Adapter:readPlayer` 顶部清零 `direct_p_loss/dot_p_loss` 并改用 `applyDirectPlayerLoss`（只有动作变化/受击保持窗口内的掉血为直接伤害，DoT 只进 `dot_p_loss`）；`Adapter:collect` 伤害归因 `mon.p_loss = player.direct_p_loss`（单机连招观察路径不再含 DoT）；单招代理/多人路径原本即用 `direct_p_loss`/`partyDirect`。因此 `Pool:observe` 的 `entry.player_loss/max_hit/hits`（含善意 `hasDamage` 前提）在单机、多人、单招所有路径均只统计直接伤害，持续伤害不计入善意判定。
- 追加深度优化（仍 6.6.6）：`Main:logRawMonsterIds` 改数值缓存（`_raw_id_seen`/`_raw_sub_seen`），每采样不再拼接字符串；`Micro:update` 缓存局部 `states`/`flying_trace`；`Micro:trackTransition` 缓存局部 `cfg`；`Main:tickInner` 缓存局部 `frame` 减少每帧 `self.frame` 字段读取。
- 仍 6.6.6；检测：语法/离线自检 21/21、临时测试（prepare/延迟静默/离开唤醒/bFilter 排除过渡）、编译通过。

### v6.6.6 追加：移除营地静默
- 原因：营地静默实机未生效（本地三处/git 因此前审批被拒仍为 6.6.5，6.6.6 DLL 未同步），按用户要求直接移除营地静默机制。
- `scripts/ai/main.lua`：删除 `townSilentTick`/`enterTownSilence`/`campHotkeys`/`town_silent`/`town_pending_at`/`pendingTownMap` 等静默逻辑；不再调用 `setTownQuiet`（钩子失败重试恢复 10s 一次/上限 30 次）。进入营地仅执行 `prepareTownVisit`：`miner:flushAll` + `saveAll("进入营地")` + `resetForMapSwitch`（清空内存/强制关学习，不 `reloadConfig`）+ `resetDeathRule`，**不延迟、不静默，营地内继续正常运行与完整热键/日志**；`townCheck` 每 30 帧强制刷新地图检测进出；离开营地：`leaveCamp` → 唤醒学习 + `pendingDeleteAt = now + map_auto_delete_delay(2.0)`；`sample` 换图分支同样处理进入/离开营地（幂等）。
- 优化（编译前）：删除每帧 town 静默判断/取模/早退分支，热键统一走批量按下沿；`prepareTownVisit` 以 `in_camp/camp_map` 幂等防重复保存清空。
- `scripts/ai/config.lua`：`town_silent_delay` 移除（注释保留废弃说明）。
- 仍 6.6.6；检测：语法/离线自检 21/21、临时测试（营地进入仅保存/关学习/清空一次、不静默；离开营地唤醒+2s Del）、编译通过。

## v6.6.7（2026-12-27）

### F5 一键自动开关范围修正：换图自动学习 + 回营地清空前自动保存 + 离开营地自动唤醒/Del
- `scripts/ai/main.lua` `Main:prepareTownVisit`：进入营地的固有状态（关闭学习、清空内存、不热重载配置）保持不变；F5 开启时在 `resetForMapSwitch` 清空内存**之前**直接结算并保存（`miner:flushAll(now)` + `saveAll("进入营地")`），再执行清空；F5 关闭时不保存（直接清空内存/关闭学习）；日志按开关状态分别输出。
- `Main:leaveCamp`：改为受 F5 控制——开启时 `autoStartLearning(now)` + `pendingDeleteAt = now + map_auto_delete_delay(2.0)`（延迟 2s 自动 Del）；关闭时清空 pending 且不唤醒学习、不自动 Del；`Main:sample` 离开营地分支日志改为“地图切换 %d → %d，离开营地”（由 `leaveCamp` 记录具体开关结果）。
- `scripts/ai/config.lua`：注释更新 F5 三项控制范围与默认开启；`map_auto_delete_delay` 注明受 F5 控制。
- `scripts/ai/log_en.lua`：新增/更新对应中文日志英文映射。
- 版本 6.6.6 → 6.6.7（`core.lua`、`CMakeLists.txt`、`README.md`、`README.en.md` 同步）。
- 检测：全量 Lua 语法检查 24/24 通过、离线自检 21/21 通过、临时行为测试通过（F5 开进营地先 flushAll+saveAll 再 reset、F5 关不保存仍清空、进营地幂等、F5 开离开唤醒+2s Del、F5 关离开不唤醒不 Del）；重新生成内嵌脚本并编译 DLL。
- 打包前优化：`Main:leaveCamp` 缓存 `delay` 局部变量，避免重复读配置表/重复计算；`Main:prepareTownVisit` 去掉与 `resetForMapSwitch` 重复的 `pending` 清零。
- 本地三处同步：**待执行**（工作区外写入审批被拒；编译产物已在 `build/deploy/nativePC/plugins/MHW-AILearn.dll`，需用户批准后运行 `build/_sync_local.py` 或手动复制到桌面 cd、桌面 zip、游戏 `nativePC/plugins`）。

### v6.6.7 追加：回营地同时执行一次配置热重载（不影响 F5 状态）
- `scripts/ai/main.lua` `Main:prepareTownVisit`：在 F5 自动保存（`flushAll` + `saveAll`）之后、`resetForMapSwitch` 清空之前调用一次 `self:reloadConfig()`；热重载是回营地固有行为，F5 开/关都会执行。
- `reloadConfig` 内部已保留运行时状态：`keep_auto_proxy = self.auto_proxy_learning` 并在重载后恢复（`F5` 开/关状态、模式、单招观察开关均不变）。
- 日志/注释/`log_en.lua`/`config.lua`/README 中英文同步改为“回营地热重载配置”。
- 仍为 6.6.7；检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时行为测试通过（F5 开进营地 flushAll→saveAll→reloadConfig→reset；F5 关 reloadConfig→reset 且不保存；F5 开/关离开营地行为不变）；重新生成内嵌脚本并编译 DLL。

### v6.6.7 追加：去重“离开营地自动学习”与“非营地换图自动学习”
- 现象：离开营地时 `townCheck` 先调 `leaveCamp`（`autoStartLearning` + 2s 自动 Del），随后 `sample` 换图分支又走“非营地换图自动开启学习”再次调用 `autoStartLearning` 并打印日志。
- 按用户选择保留“地图切换/非营地换图”统一逻辑：`Main:sample` 换图分支把非营地统一为 —— 先 `if self.in_camp then self:leaveCamp(now) end`，再由 `self.auto_proxy_learning` 统一决定 `autoStartLearning(now)` 并打印“地图切换 %d → %d，非营地：保留内存，自动开启学习”/关闭提示；删除 `elseif self.in_camp` 的重复自动学习分支。
- `Main:leaveCamp` 改为只切营地状态（`in_camp/camp_map`）与调度 2s 自动 Del（F5 开：`pendingDeleteAt = now + delay`；F5 关：清 pending 不自动 Del），不再调用 `autoStartLearning`；日志改为“离开营地：%.1f 秒后自动执行 Del 进入代理”/“离开营地：一键自动化已关闭，不自动 Del”。
- `log_en.lua`、`config.lua` 注释、README（中英文）同步；检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时行为测试通过（leaveCamp 不调用 autoStartLearning，F5 开设置 2s Del / F5 关清除；回营地热重载顺序不变）；重新生成内嵌脚本并编译 DLL。

### v6.6.7 追加：删除“离开营地 2 秒后自动 Del”（与非营地保存逻辑重复）
- `scripts/ai/main.lua` `Main:leaveCamp`：只保留切营地状态（`in_camp/camp_map`、清 `pendingInsertAt`、`resetDeathRule`）与日志“离开营地：已切换为非营地状态”；删除 `pendingDeleteAt` 调度与 F5 分支。
- `Main:tickInner`：删除 `pendingDeleteAt` 到点自动 `onDelete` 的整块逻辑（含无学习数据跳过日志、换图残留清理）；自动学习仍由 `sample` 的非营地换图统一分支按 F5 处理，保存/代理走后续正常流程（如代理怪物死亡延迟 3s 自动 Del）。
- 清理已无引用的 `pendingDeleteAt` 字段赋值、`hasLearnedDataForMonsters` 函数；`config.lua` 的 `map_auto_delete_delay` 置 0 并注释废弃（保留字段兼容）。
- `log_en.lua`、`config.lua` 注释、README（中英文）同步；检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时行为测试通过（leaveCamp 只切状态不调度 Del、回营地热重载顺序不变、统一换图逻辑只开启一次学习）；重新生成内嵌脚本并编译 DLL。

### v6.6.7 追加：营地切换并入地图切换统一逻辑（按 4 张 town_maps 白名单）
- 概念统一：营地/非营地不是独立状态，营地切换就是地图切换（`town_maps` = 4 张白名单地图 301/302/305/306）；移除 `in_camp/camp_map` 状态以及 `prepareTownVisit`/`leaveCamp` 两个独立函数。
- 新增 `Main:onMapChange(id, now)`：`last_map` 变化时统一处理：
  - 目标在白名单（营地）：F5 开启先 `miner:flushAll(now)` + `saveAll("进入营地")`；随后 `reloadConfig()`（保留 F5/模式/单招观察开关）、`resetForMapSwitch()`、`resetDeathRule()`；日志“地图切换 %d → %d（营地）：…”。
  - 目标不在白名单（非营地）：`resetDeathRule()`、清 `pendingInsertAt`；F5 开启 `autoStartLearning(now)`，关闭时不自动开启学习/代理；日志“地图切换 %d → %d，非营地：…”。
- `Main:sample` 换图块改为 `onMapChange`（首次 `last_map` 仍只记录）；`Main:townCheck` 改为每 30 帧强制刷新 `mapId(true)`，`last_map` 变化时调用统一 `onMapChange`（不再单独判断进出营地）。
- `log_en.lua`、`config.lua` 注释、README（中英文）同步；检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时行为测试通过（F5 开/关 × 营地/非营地切换顺序与日志、townCheck 触发统一处理）；未打包，待用户审核逻辑。

### v6.6.7 追加：F5 与地图切换最终收敛（按用户最终要求重排）
- 地图切换统一入口 `Main:onMapChange`（`sample` 与每 30 帧 `townCheck` 在 `last_map` 变化时调用，同一变化只处理一次）；营地/非营地按 4 张 `town_maps` 白名单判断。
- 营地（4 张白名单）：
  - 固有机制（无论 F5）：`reloadConfig()`（保留 F5/模式/单招观察开关）+ 关闭学习 + 清空内存（`resetForMapSwitch`，含清空 `pendingDeleteAt`）。
  - F5 连携：回营地前学习仍开启（`learning` 或 `learning_in_fixed`，说明有未保存数据）→ 清空前先 `miner:flushAll(now)` + `saveAll("进入营地")`；F5 关闭或学习未开启 → 不自动保存。
- 非营地：
  - F5 开启：`autoStartLearning(now)` 自动开启学习 + `pendingDeleteAt = now + map_auto_delete_delay(2.0)`；到点用 `hasLearnedDataForMonsters` 判断：有学习数据 → `onDelete(now)` 进入代理（未学习则不代理，保持学习模式，日志“地图切换后无怪物学习数据，跳过自动 Del（保持学习模式）”）；无数据 → 跳过。
  - F5 关闭：清 `pendingDeleteAt`，不自动开启学习/代理。
- 恢复 `hasLearnedDataForMonsters`、`pendingDeleteAt` 及清理（Insert/Delete/Home/F5 关/resetForMapSwitch）；移除废弃字段 `pendingInsertAt`；`config.lua` 的 `map_auto_delete_delay` 恢复 2.0 并更新注释；`log_en.lua`、README（中英文）同步。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时行为测试 15/15 通过（营地 F5 开/关 × 学习开/关/边代理边学习、非营地 F5 开/关、未学习不代理判断、配置值）；未打包，待用户审核。

### v6.6.7 深度优化（打包前）
- 死代码清理：
  - `scripts/ai/main.lua`：删除已无调用的 `Main:setTownQuiet`、`Main:resolveLoaderConfig`、`Main:setLoaderLogging` 以及 `_town_quiet` 字段（营地静默移除后的遗留）。
  - `src/mhwai_runtime.cpp`：删除 `g_town_quiet`、`script_set_town_quiet`、`lua_register("MHW_AILearn_SetTownQuiet", ...)` 及怪物钩子重试条件中的 `!g_town_quiet` 判断，更新重试注释。
- 热路径优化：
  - `Main:sample`：地图切换检测不再每帧写 `self.last_map` —— 仅地图变化时才写/触发 `onMapChange`，地图不变时零字段写入；`last_map` 使用局部变量。
  - `Main:townCheck`：缓存局部 `last_map` 再比较。
  - `Main:hotConfig`：新增 `mapDeleteDelay` 缓存项（`tonumber(cfg.map_auto_delete_delay) or 2.0`），`onMapChange` 非营地分支直接读取，避免换图时重复 `tonumber`/配置表查找；`reloadConfig` 置空 `_hot` 后自动重算。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时行为测试 11/11 通过（营地 F5 开/关 × 学习开/关/边代理边学习、非营地 F5 开/关、未学习不代理判断、`hotConfig` 默认延迟、配置值）；`build.bat` 编译通过。

### v6.6.7 修复：`Micro:trackTransition` 中 `local cfg = cfg` 自引用导致 nil
- 现象：实机日志 `帧更新异常: ai/micro_executor.lua:935: attempt to call a nil value (local 'guardCfg')`（调用栈 `trackTransition` → `update` → `microFrame`）。
- 根因：`scripts/ai/micro_executor.lua` 的 `Micro:trackTransition` 开头写成 `local cfg = cfg`，右侧解析为不存在的全局 → `cfg = nil`，随后访问配置字段/调用守卫时抛 nil 错误。
- 修复：改为 `local cfg = self.config`；删除多余的 `local guardCfg = cfg` 中间变量，大招守卫直接使用 `cfg`（`micro_big_move_guard/min_victims/victim_loss/require_no_self_loss`）。
- 深度优化（同轮）：`party_distances` 去重循环用 `diff = ed - d; diff > -0.5 and diff < 0.5` 替代 `math.abs`（减少每次样本的 C 函数调用）；`Micro:update` 中 4 处重复的 `self.config` 访问改用函数内已缓存的局部 `cfg`（`micro_skip_nonattack`/`isForbiddenTHK`/`micro_intercept_chance`/`micro_a_dir_weight_bonus`/`micro_skip_cooldown`）。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时测试 `trackTransition` 配置读取正常（`a_transition` 随 `transition_pool_enabled` 变化，不再报错）；重新编译 DLL 并同步本地三处。
- 备注：实机日志中的行号 935/612 与当前源码行号不符，属于游戏进程仍在运行旧版内嵌 DLL 的旧脚本；需重启游戏加载新 DLL 后验证。

### v6.6.7 追加：单招模式 A→B 代理命中门（A 先命中才接 B + 命中后 5s 免检测）
- 需求（用户确认）：单招模式 A 接 B 必须 A 先有命中（避免打空气）；命中后 5 秒内无需再检测 A 是否命中即可接 B；命中判定沿用本地/队伍口径，且被无敌帧/见切躲避（有命中无伤害）也算命中。
- `scripts/ai/config.lua`：新增 `Config.micro_hit_detect_cooldown = 5.0`（A 命中后免检测窗口秒数）。
- `scripts/ai/micro_executor.lua`：
  - `buildTune` 缓存 `hitDetectCooldown`。
  - 新增 `Micro:trackContact(mon, player, state, now)`：与学习范围门无关、每帧对目标怪做 A 命中检测——累计直接伤害（`player.direct_p_loss`/`p_loss` 或 `mon.party_p_loss`）达到 `hitThreshold`，或 A 出招窗口内 `adapter.player_action_changed_at`/`party_action_changed_at >= contact_since`（无伤命中也算）；命中时置 `state.a_contact=true` 并写 `state.hit_ok_until = now + 5.0`。A 切换/释放后重新跟踪时重置 `a_contact`/`contact_acc`/`contact_since`，保留 `hit_ok_until` 5 秒窗口。
  - 新增 `Micro:canProxyByHit(state, now)`：`state.a_contact` 或 `now <= state.hit_ok_until` 才允许 A→B。
  - `Micro:update`：在空闲跟踪 A 前调用 `trackContact`；在写 B 前的门控中新增命中门，未命中且窗口过期时返回并限频诊断 `[单招] 暂未代理 当前招=%d：A 未命中（等待命中检测）`（日志英文映射同步）。
  - 不改变原学习语义：`a_hit`（直接伤害命中）与过渡池/权重逻辑保持不变，命中门仅新增 `a_contact`/`hit_ok_until` 状态。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时测试 11/11 通过（无命中不接 B、阈值累计、5s 窗口内免检测、窗口过期阻断、无伤动作变化命中、旧时间戳不算、队伍直接伤害命中）；重新编译 DLL 成功（哈希 c0208f392a09a0e1）。
- 本地三处同步：**待执行**（本次工作区外写入审批被拒；需用户批准后运行 `build/_sync_local.py` 或手动复制 `build/deploy/nativePC/plugins/MHW-AILearn.dll` 到桌面 cd、桌面 zip、游戏 `nativePC/plugins`）。

### v6.6.7 调整：单招 A→B 命中检测冷却 5 秒 → 8 秒
- `scripts/ai/config.lua`：`micro_hit_detect_cooldown` 5.0 → 8.0。
- `scripts/ai/micro_executor.lua`：`buildTune` 回退默认值与 `trackContact` 回退默认值 5.0 → 8.0；相关注释 5 秒 → 8 秒。
- `README.md` / `README.en.md`：单招命中门说明 5 秒/5.0 → 8 秒/8.0。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时测试通过（命中后 8 秒窗口 `hit_ok_until = now + 8`、窗口内放行/过期阻断、无伤动作变化命中、队伍直接伤害命中）；重新生成内嵌脚本并编译 DLL。
- 编译产物：DLL 哈希 `8c797593d4dadfa6`；同步状态：桌面 `MHW-AILearn cd` 与桌面 `MHW-AILearn.zip` 已同步；游戏 `nativePC/plugins/MHW-AILearn.dll` 因游戏进程占用未能覆盖（仍为旧哈希 `de61446202ebc504`），需关闭游戏后重新运行 `build/_sync_local.py` 或手动复制。

## 历史优化摘要（6.0–6.3.2，简录）

- 日志热路径：复用参数/映射缓冲，去掉格式化 `pcall`，缓存 `LogText`；怪物名 `MonsterNames.localize` 在文本无 `em%d%d%d` 时直接返回。
- 时钟与队伍读取：`Clock:now()` 的 `os.time()` 降频；队伍槽位指针缓存、复用表；`partyLoss` 减少每 2 帧的 C 调用与分配。
- 快照复用：`prepareFrame` 指针映射增量更新；`readPlayerFrame`/`readMonsterFrame` 直接复用 C++ 快照表；C++ 怪物快照移除未使用的 `hp_ptr`/`action_ptr` 字段写入。
- 学习/灼烧配置缓存：`Micro:burnConfig()` 阈值缓存、`trackBurn` 快速跳过、`observeCombos` 仅在需要时通知；`trackBurn` 状态机退出 10 秒冷却。
- 说明：以上为历史摘要，具体提交与细节见 Git 历史及各版本 README。

### v6.6.7 深度优化（第 2 轮，打包前）
- 修复运行时错误：`scripts/ai/micro_executor.lua` `Micro:settleTransition` 引用未定义的全局 `cfg`（`local tpOn = tp and cfg.transition_pool_enabled ...`），动作切换结算/代理截断时触发 `attempt to index a nil value (global 'cfg')`；补充 `local cfg = self.config`。
- C++ `engine/src/lua/lua_fast.h` `System_Fast_ReadParty`：外层队伍数组与每个槽位表改为注册表复用 + 字段增量写入（`PartySlotWritten` 缓存，仅槽位/指针变化时全量写，并清理尾部槽位与缓存）；不再每 3 帧创建 1+N 张 Lua 表，降低 GC 压力。
- `scripts/ai/adapter.lua`：`directionOf` 拆出 `directionOfPos(mon, px, pz)`，四元数读取提升为模块级 `readQuatAt`（多返回值），诊断日志改为异常路径专用 `logDirDebug`（不再每次调用创建 `readQuat/debugQuat/str` 闭包与四元数临时表）；`hitDirsOf` 直接调用 `directionOfPos`，去掉 `check` 闭包与 `{x,z}` 临时表；`partyLoss` 缓存 `self.config` 的 `micro_hit_react_hold/micro_heal_hold`，去掉内循环 `tonumber(vx)/tonumber(vz)` 与重复的 `healUntil[ptr]` 查表。
- `scripts/ai/main.lua`：`observeCombos` 的 DoT 通知复用 `s._burn_state` 临时表（避免持续伤害期间每次观察分配新表）；`traceFlying` 改为 `frame.monsters` 判空后再遍历（去掉 `or {}` 空表分配）。
- `scripts/ai/micro_pool.lua`：`pickWeighted` 将循环内不变的配置/阶段常量（善良/恶意评分权重、阈值与默认值）提取到循环外，循环内缓存 `entry` 局部变量；评分公式与随机序列保持不变。
- 检测：全量 Lua 语法检查全部通过；离线自检 21/21 通过；临时行为测试 15/15 通过（`settleTransition` 三种分支不抛错；`directionOf` 重构前后 36 组四元数×位置结果完全一致、0x1A0 回退、无效四元数返回 nil 且诊断只记一次；`hitDirsOf` 队伍/本地命中方向；`partyLoss` 在复用表下 20%/10% 掉血累计正确）；`pickWeighted` 新旧版本 400 组随机数据对照 0 组不一致；`build.bat` 重新生成内嵌脚本并编译通过（DLL 哈希 `09febbd19e1777a5`，编译日志仅既有第三方/引擎警告）。
- 本地三处同步：已同步（桌面 `MHW-AILearn cd`、桌面 `MHW-AILearn.zip`、游戏 `nativePC/plugins/MHW-AILearn.dll` 的 DLL 哈希均为 `09febbd19e17`）。

### v6.6.7 调整：单招 A→B 命中检测冷却 8 秒 → 21 秒（不改版本号）
- `scripts/ai/config.lua`：`micro_hit_detect_cooldown` 8.0 → 21.0。
- `scripts/ai/micro_executor.lua`：`buildTune` 回退默认值、`trackContact` 回退默认值 8.0 → 21.0；相关注释 5s/8 秒 → 21 秒。
- `README.md` / `README.en.md`：单招命中门说明 8 秒/8.0 → 21 秒/21.0。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时测试通过（命中后 `hit_ok_until = now + 21`、窗口内放行/过期阻断、无伤动作变化命中、队伍直接伤害命中）；重新生成内嵌脚本并编译 DLL。
- 版本保持 6.6.7，不新建版本号。

### v6.6.7 追加：单招选招用最近玩家距离 + 怪物血量<5%不代理 + 队友统计白名单（排除随从猫）（不改版本号）
- `scripts/ai/config.lua`：`safe_guard.min_hp_ratio = 0.05`（怪物血量比例低于 5% 不再发起代理）；新增 `party_probe_enabled = true`、`party_probe_interval = 5.0`、`party_probe_max = 12`（随从猫槽位探测日志，低频、有限次，确认后可关闭）。
- `scripts/ai/adapter.lua`：
  - `canIntervene` 在怪物存活检查后新增低血守卫：`hp / hp_max < safe_guard.min_hp_ratio` 时返回 `false, "monster_low_hp"`（单招 `Micro:canAct` 与连招 `executorFrame` 共用）。
  - 新增真实玩家槽位白名单 `isPlayerSlot`（本地玩家按 `player_ptr` 指针直接确定；其余按玩家槽位 0..3），`isPalicoSlot = not isPlayerSlot`；`partyLoss` 只统计玩家槽位，随从猫等非玩家槽位的 HP/位置/动作/回血/受击全部忽略（不入 `party_victims` / `party_positions` / `party_actions` / 回血位置）。
  - `partyLoss` 每次维护 `party_positions`（在场玩家坐标；无队伍数据/关闭统计时清空）；新增 `nearestPlayerDistance(mon)`：本地玩家 + 在场玩家槽位中离怪物最近者的 2D 距离，无可用位置回退 `mon.distance`。
  - 新增 `logPartyProbe`（间隔 5 秒、最多 12 次）：打印每个在场槽位的 slot/ptr/本地玩家 ptr/hp/坐标与槽位结构 0x00..0x4C 原始 32 位值，用于实机确认随从猫槽位分布（玩家槽位 0..3 的白名单假设以该日志为准）。
- `scripts/ai/micro_executor.lua`：`contextOf` 选招距离池优先取 `adapter:nearestPlayerDistance(mon)`（最近真实玩家距离，不含猫），无有效数据回退 `mon.distance`；回血优先覆盖逻辑保持。
- `scripts/ai/log_text.lua`：新增 reason `monster_low_hp` 中英文；`scripts/ai/log_en.lua`：队伍探测日志英文映射。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时功能测试 17/17 通过（低血边界/关闭、最近玩家距离与池分类、槽位白名单与本地玩家指针、猫槽位排除、探测日志限频与上限）；重新生成内嵌脚本并编译 DLL。

### v6.6.7 追加：真实玩家白名单加入 hp_max 阈值（真实玩家满血大概率 200hp）
- `scripts/ai/config.lua`：新增 `party_player_min_hp_max = 150`（槽位 0..3 中 hp_max 低于该值按非玩家/随从猫处理；<=0 关闭）。
- `scripts/ai/adapter.lua`：`isPlayerSlot` 在槽位 0..3 白名单基础上要求 `hp_max >= party_player_min_hp_max`（hp_max 不可用时按槽位放行；本地玩家指针匹配不受阈值限制）。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时功能测试 17/17 + 6/6 通过；重新生成内嵌脚本并编译 DLL。

### v6.6.7 追加：联机随从猫探测日志增强（记录槽位布局与地址，不改版本号）
- `scripts/ai/config.lua`：`party_probe_interval` 5.0 → 10.0、`party_probe_max` 12 → 120（覆盖一局联机采集；注释说明 1~2 人带随从猫、3~4 人无随从猫的对比用途）。
- `scripts/ai/adapter.lua`：`logPartyProbe` 改为输出：① 布局行（map、有效槽位索引列表、玩家白名单计数、本地玩家指针/坐标）；② 每槽位行（slot、slotBase 绝对地址、ptr、本地 ptr、player 白名单结果、hp/hp_max、fsm/lmt、坐标、槽位结构 0x00..0x4C 原始 32 位、sPlayer 实体 0x00..0x3C 原始 32 位、实体 0x6260..0x629C 原始 32 位）；新增模块级 `intWords` 辅助函数。
- `scripts/ai/log_en.lua`：新增布局行/槽位行英文映射。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时功能测试 17/17 + 6/6 通过；重新生成内嵌脚本并编译 DLL。
- 探测日志限频修复：布局行/槽位行改用独立日志 key（`party_probe_layout`、`party_probe_<slot>`），避免同轮多行被 `Log:allowed` 的 0.5 秒同 key 限频丢弃；已确认开关：`party_probe_enabled=true`、`log_level=2`、`print_enabled=true`。
- 探测触发增强：`partyLoss` 在空队伍/基址无效时也调用 `logPartyProbe`（输出布局 `slots=[]` 或 `[队伍探测] 基址无效（未进任务或队伍数组未就绪）`，日志 key `party_probe_base`），便于实机定位未触发原因；`log_en.lua` 同步映射。实机日志检查：09:40:57 新 DLL 启动后无探测行（未进任务/未触发），待实机确认。
- 探测日志落盘修复：Lua `self.log:info` 只写游戏内面板、不落 `MHW-AILearn.log`（文件仅 `diag_log`/脚本错误等 C++ 日志）；新增 `probeLog` 在写面板的同时调用 `MHW_AILearn_DiagLog` 把布局行/槽位行/基址无效诊断写入磁盘日志，便于联机采集分析。

### v6.6.7 追加：探测日志独立定时触发并扩展采集（全 24 槽/玩家基址/实体列表）
- 实机日志分析（单人 1 人 1 猫，猫退出再进）：布局始终 `slots=[3] players=1`（本地玩家位于槽位 3，`slotBase=0xD71DC2A0`/`0xD663C2A0`），`ReadParty` 的 24 槽数组未出现随从猫槽位；双人任务时段（10:16-10:20）无探测行（原探测依赖 `partyLoss` 调用，AI 关闭/部分状态下不触发），10:20:39 回营地后才出现 `slots=[3]`。
- `scripts/ai/main.lua`：`Main:tickInner` 每 30 帧调用 `adapter:probeTick(now)`（位于 `mode=off` 早退之前），独立于 AI 模式与战斗状态。
- `scripts/ai/adapter.lua`：新增 `probeTick`（10 秒节流/上限检查后调用 `fastParty` + `logPartyProbe`）；`logPartyProbe` 扩展输出：全 24 槽原始指针 `全槽 ptrs=[...]`、玩家基址结构（PlayerBasePlot）前 0xD0 指针 `玩家基址 plot=... ptrs=[...]`、`MHW_AILearn_GetAllMonster` 实体列表（最多 16 项：ptr/id/fsm/坐标），便于定位随从猫地址。
- `scripts/ai/log_en.lua`：新增三条英文映射。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时功能测试 17/17 + 6/6 通过；重新生成内嵌脚本并编译 DLL。

### v6.6.7 追加：关闭探测日志并清理探测热路径开销（不改版本号）
- 探测采集已完成（单人/双人实测：`ReadParty` 24 槽仅玩家，猫不在槽位/PlayerBasePlot 指针/实体列表），`Config.party_probe_enabled` 默认 `true` → `false`（需要重新采集时改 `true`）。
- 热路径清理：`Adapter:partyLoss` 移除每轮（每 3/15 帧）对 `logPartyProbe` 的调用；`Main:tickInner` 的独立探测调用改为受 `hot.probe`（`hotConfig` 派生缓存）控制，默认关闭时仅一次布尔判断；`partyLoss` 槽位过滤由 `not self:isPalicoSlot(item)` 改为直接 `self:isPlayerSlot(item)`（少一层方法调用）；`isPlayerSlot` 的 `hp_max` 阈值缓存到 `_playerMinHpMax`（`Adapter:setConfig` 热重载时清空重算）。
- 日志：探测落盘/面板输出只在 `party_probe_enabled=true` 时执行，默认关闭后不再有探测日志开销；其它运行日志级别不变（`log_level=2`）。
- 检测：全量 Lua 语法检查通过、离线自检 21/21 通过、临时功能测试 17/17 + 6/6 通过；重新生成内嵌脚本并编译 DLL。
