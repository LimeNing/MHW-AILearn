# MHW-AILearn

[English](README.en.md) | 简体中文

面向《怪物猎人：世界》（Monster Hunter: World）的**怪物行为学习与代理出招**模组（v6.6.7）。

MHW-AILearn 以 Stracker's Loader 兼容插件（DLL）的形式加载到游戏进程，内置 Lua 运行时，在战斗中持续观察怪物的行为与伤害数据，学习对玩家有效的单招与连招，并在后续战斗中**代理怪物出招**，让怪物逐步适应玩家的打法。

> ⚠️ 这是会修改游戏内怪物行为的模组，请遵守游戏与平台的相关规则，自行评估并承担使用风险。

## 功能特性

- **双学习模式**
  - 连招学习：按时间与伤害切分玩家承伤片段，生成候选连招，按伤害、命中、击杀等维度加权评分（含贝叶斯收缩），固化为 Top-N 策略。
  - 单招学习（默认）：以 Bandit（UCB1 / epsilon-greedy / greedy）方式学习 A→B 招式派生，支持距离分池、飞行/过渡动作池、四向命中记录，并统计多人队伍的总承伤。
- **代理出招**：在安全守卫（任务中、双方存活、距离范围内等）通过后，按学习到的策略接管怪物动作，带冷却、频率限制与重试上限。
- **单招命中门**：单招模式 A→B 需要 A 先命中（直接伤害达到阈值，或 A 出招期间玩家/队伍出现受击动作变化——被无敌帧/见切躲避无伤害也算命中）；命中后 21 秒内免检测可直接接 B（`micro_hit_detect_cooldown=21.0`）；未命中且免检测窗口过期时不接 B，避免打空气。
- **阶段化难度档案**：随怪物血量进入 `benevolent`（善意）/ `wounded` / `low_hp` / `critical` 阶段，动态调整出招倾向与探索强度。
- **危险动作隔离**：`RiskActionPool` / `ForbiddenFSM` / `ForbiddenTHK` 过滤会让怪物卡死、进入无敌帧或非战斗状态的招式和动作。
- **轻量持久化**：默认仅在内存中保存；显式开启 `persist_to_disk` 后按怪物 ID 版本化保存为 Lua 数据文件，带备份轮转。
- **游戏内日志面板**：基于 D3D11 Hook 的覆盖层，不依赖外部 UI 库；支持中文/英文切换。
- **自动代理学习**：`F5` 一键自动化学习并代理，**默认开启**。营地/非营地统一按 4 张 `town_maps` 白名单地图在**地图切换**时处理：
  - 切到营地地图（4 张白名单）：固有执行热重载配置（保留 F5 开关状态）、关闭学习、清空内存；F5 开启且回营地前学习仍开启（有未保存数据）时，在清空**之前**先自动保存（`flushAll` + `saveAll`）；F5 关闭则不自动保存。
  - 切到非营地图：保留内存；F5 开启时自动开启学习，并延迟 2 秒自动执行 Del 进入代理，且**仅当前地图怪物已有学习数据时才自动 Del**（无数据保持学习模式，未学习不代理）；F5 关闭时不自动开启学习/代理。
  - 打印“一键自动化学习并代理：开/关”。

## 运行模式与热键

运行模式由配置项 `Config.mode` 决定：

| 模式 | 说明 |
| --- | --- |
| `learning` | 原生学习（默认）：只记录与学习，不代理出招 |
| `fixed` | 代理出招：使用已固化的策略/单招池接管怪物动作，并可用于迭代出招 |
| `off` | 完全停用 |

| 热键 | 功能 |
| --- | --- |
| `Insert` | 开始 / 暂停学习 |
| `Delete` | 学习模式下：结算并进入代理出招；代理模式下：迭代出招 / 更新检查点，同时开启学习 |
| `Home` | 退出代理并同时退出学习 → 回到原生学习 |
| `F5` | 一键自动化学习并代理（开 / 关） |
| `F6` | 显示 / 隐藏日志面板 |
| `F7` | 面板与日志中文 / 英文切换 |
| `F12` | 连招模式 / 单招模式切换 |

## 安装

1. 安装并配置 [Stracker's Loader](https://www.nexusmods.com/monsterhunterworld/mods/1982)（MHW 模组加载器）。
2. 将本仓库的 `build/deploy/nativePC` 文件夹复制并合并到游戏根目录（通常为 `.../Monster Hunter World/`，即让 `nativePC/plugins/MHW-AILearn.dll` 生效）。
3. 启动游戏。DLL 会延迟约 2 秒完成初始化：加载日志面板并启动 Lua 运行时。

`nativePC/plugins/` 下主要文件：

| 文件 | 说明 |
| --- | --- |
| `MHW-AILearn.dll` | 模组主体（C++ 运行时 + 内嵌 Lua 脚本） |
| `MHW-AILearn.panel.jpg` | 日志面板背景图（可选，缺失时回退纯色背景） |
| `MHW-AILearn.exp` / `MHW-AILearn.lib` | DLL 链接产物，仅编译时需要，分发时无需复制 |

同目录下可选的控制文件：

- `MHW-AILearn.no-overlay`：存在时不加载日志面板
- `MHW-AILearn.no-draw`：存在时不绘制面板（但逻辑仍在）

运行时日志文件位于 DLL 同目录的 `MHW-AILearn.log`。

## 配置

所有可调参数集中在 [`scripts/ai/config.lua`](scripts/ai/config.lua)，包含采样频率、连招切分阈值、评分权重、Bandit 参数、单招拦截概率、阶段化档案、安全守卫、数据目录与日志等。修改后在切换到营地 4 图时自动热重载（`F5` 为一键自动化开关，默认开启）。

注意：运行时脚本**内嵌在 DLL 中**，修改 `scripts/` 下的源码后需要重新生成嵌入源码并重新编译 DLL 才能生效（见下方“从源码构建”）。

## 数据与持久化

- 数据目录由 `Config.data_dir` 指定，默认 `MHW-AILearn/data`（相对游戏工作目录）。
- 结构：`index.lua`（索引）与 `monsters/<monster_id>.lua`（每只怪物一个版本化数据文件），写入采用临时文件替换，并保留 `*.bakN.lua` 备份。
- 是否写盘由 `Config.persist_to_disk` 控制；该值在 `config.lua` 中默认为 `true`，代码内部默认关闭（仅内存）。若希望严格禁止写盘，请将其设为 `false`。

## 从源码构建

依赖：

- Windows x64，MSVC（Visual Studio C++ 工具链）
- 仓库内已包含的 Lua 源码（`deps/engine/lua`）、LuaFileSystem 与 SafetyHook / Zydis（`deps/safetyhook`）
- 旧引擎接口头（`engine/src`）

步骤：

1. **生成内嵌脚本**（把 `scripts/` 打包为 `build/generated_embedded_scripts.cpp`，`scripts/ai/sim/` 测试脚本不嵌入）：

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File tools\gen_embedded_scripts.ps1
   ```

2. **编译 `MHW-AILearn.dll`**：使用 MSVC x64 将 `src/` 下的运行时、UI 代码、`deps/` 下的 Lua 与 SafetyHook/Zydis，以及上一步生成的 `build/generated_embedded_scripts.cpp` 编译链接为 DLL，输出到 `nativePC/plugins/`。

   > 仓库当前未附带主 DLL 的构建脚本/工程文件；`build/deploy/nativePC/plugins/MHW-AILearn.dll` 为已编译产物。重新编译时请自备 MSVC 工程（或命令行构建脚本），并确保导出函数（`Load`、`MHW_AILearn_*`）和编译宏与现有产物一致。

3. **Lua 语法检查**（可选）：`build/make_luacheck.bat` 会调用 Visual Studio 的 `vcvars64.bat` 编译 `build/lua_check.exe`（Lua 解释器），随后可用 `build/check_all_lua.lua` 批量校验脚本语法。注意该脚本中的 VS 路径为硬编码，需按本机环境调整。

## 目录结构

```
MHW-AILearn/
├─ src/                 C++ 运行时源码
│  ├─ dllmain.cpp       导出入口、引导线程
│  ├─ mhwai_runtime.cpp 内嵌 Lua 运行时、游戏 Hook、脚本加载
│  ├─ core/             诊断日志、内存、语言、内嵌脚本接口
│  └─ ui/               D3D11 日志面板与日志缓存
├─ engine/src/          旧引擎接口头（lua_fast.h、game_utils.h）
├─ deps/                第三方源码（Lua、lfs、SafetyHook、Zydis 等）
├─ scripts/             Lua 脚本（打包进 DLL）
│  ├─ ai_main.lua       Lua 入口（on_init / on_time）
│  ├─ ai/               学习、评分、策略、执行、存储等模块
│  │  └─ sim/           离线自检用例（不嵌入 DLL）
│  └─ data/             脚本内数据与清单
├─ tools/               构建辅助脚本（gen_embedded_scripts.ps1）
└─ build/               生成物、检查工具与部署产物
```

## 开发与自检

- Lua 模块职责可在 `scripts/ai/*.lua` 文件头注释中查看（`core` 工具层、`store` 持久化、`miner` 连招切分、`scoring` 评分、`policy` 策略、`learner`、`executor` 执行器、`micro_pool`/`micro_executor` 单招学习与执行等）。
- 离线自检入口为 `scripts/ai/sim/run.lua`（不依赖游戏，存储往返用例需要 `lfs` 与系统临时目录），需要让 Lua 的模块搜索路径指向 `scripts/` 目录后运行，例如使用 `build/lua_check.exe`。

## 许可证

本项目基于 [GNU General Public License v3.0](LICENSE) 发布，详见仓库根目录的 [LICENSE](LICENSE) 文件。

本项目仅用于学习与研究目的，请勿用于破坏公平性的联机场景。
