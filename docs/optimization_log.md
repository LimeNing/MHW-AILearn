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

## 历史优化摘要（6.0–6.3.2，简录）

- 日志热路径：复用参数/映射缓冲，去掉格式化 `pcall`，缓存 `LogText`；怪物名 `MonsterNames.localize` 在文本无 `em%d%d%d` 时直接返回。
- 时钟与队伍读取：`Clock:now()` 的 `os.time()` 降频；队伍槽位指针缓存、复用表；`partyLoss` 减少每 2 帧的 C 调用与分配。
- 快照复用：`prepareFrame` 指针映射增量更新；`readPlayerFrame`/`readMonsterFrame` 直接复用 C++ 快照表；C++ 怪物快照移除未使用的 `hp_ptr`/`action_ptr` 字段写入。
- 学习/灼烧配置缓存：`Micro:burnConfig()` 阈值缓存、`trackBurn` 快速跳过、`observeCombos` 仅在需要时通知；`trackBurn` 状态机退出 10 秒冷却。
- 说明：以上为历史摘要，具体提交与细节见 Git 历史及各版本 README。
