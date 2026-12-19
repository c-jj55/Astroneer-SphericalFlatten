# Astroneer - Spherical Flatten (`v0.6.1`)

> **English Summary:** A lightweight **UE4SS Lua mod** for *Astroneer* that replaces the vanilla tangent-plane flattening brush with continuous **spherical (iso-radius) flattening** centered on the current planet. Lock a target altitude radius with `Home` and flatten across the planet seamlessly without slopes or steps. Supports both host and multiplayer clients (via local prediction + 30Hz throttled RPC), makes no edits to `.pak` assets or save formats, and includes an optional helper installer (`Install.bat`) and click-through external overlay (`StartOverlay.vbs`). Requires [RE-UE4SS](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) (not bundled). Tested on Steam `1.47.12.0 Shipping` (UE 4.27) with `UE4SS v4.0.0`.

## 效果展示

### 大面积等高球面基地实拍（含顶部状态浮窗）

![大面积等高球面整平基地实景](docs/showcase.jpg)

> 锁定基准海拔 `R = 1200.18 m` 后大范围连续铺平的基地广场：地面顺着星球自然曲率延展，零起坡、零台阶，顶部为可选外置状态浮窗。

### 原版切面整平 vs 球面整平对比（2× 加速）

<p align="center">
  <img src="docs/demo.gif" width="420" alt="原版切面整平 vs 球面整平对比演示">
</p>

> 前半段为原版整平（沿切面越铺越高形成斜坡），按下 `Insert` 开启球面整平并锁定海拔后，后半段贴合星球球面平整铺开。

---

## 核心功能与解决的原版痛点

在《Astroneer（异星探险家）》原版中，大面积整平地面一直存在几个结构性痛点：

- **原版整平（`Ctrl`）**：拉出的是**直板切平面**，星球是球形的，拉远后必然越铺越歪、逐渐变成上坡。
- **对齐模组（Alignment Mod）**：只在**落笔瞬间**对齐一次球心，拖动过程仍按切面延伸，松手续接容易起台阶。
- **整平块（Leveling Block）**：受限于全局固定的体素网格朝向，通常仅在南北极和赤道 4 个传送网关正中心才垂直于重力，其他位置放置必然倾斜。

本插件通过 UE4SS 拦截 `DeformTool:HandleTerrainTool`，在开启球面整平且处于整平模式时屏蔽原版切面提交，实时根据 **笔刷当前世界落点** 与 **星球球心 `SolarBody:GetCenter()`** 计算当地反重力法线和等高球面投影点，直接提交给游戏原生体素地形接口：

- **任意地点连续球面整平**：绕星球铺设也能持续贴合球面、垂直重力，解决“越铺越歪”。
- **一键锁定基准海拔（`Home`）**：锁高后松手重来、绕开平台或走到基地另一端，都能按同一球面半径无缝衔接。
- **内置防炸保护**：
  - 跨星球自动解除旧星球海拔锁定，重建 `GameState`（回主菜单/切换存档）自动清空缓存；
  - 内置 **100 米物理差值熔断**，防止误带旧高度把地形拉坏；
  - `SequenceNumber` 按 `UInt16` 回环，`MaterialIndex = -1` 避免篡改地表原有材质颜色。
- **独立鼠标穿透状态浮窗（完全可选）**：因游戏原生私有通知 RPC 容易触发 C++ 空指针闪退，改用外部半透明顶置状态条，仅以 `FileShare.ReadWrite` 方式读取 `status.txt`，不侵入游戏进程 UI。如果不需要或不想运行外部脚本，直接省略浮窗文件也不影响插件本体使用。

---

## 实测环境

| 项目 | 实测版本 / 说明 |
| :--- | :--- |
| 游戏平台与版本 | **Steam `1.47.12.0 Shipping`**（Unreal Engine `4.27`） |
| 运行框架 | **RE-UE4SS `v4.0.0`** |
| 测试覆盖范围 | **仅在作者本人与朋友的两台 Windows Steam 电脑上运行测试过**，未在其他硬件、系统或环境做广泛兼容性测试 |
| 联机实测状态 | 房主端已实测可用；`v0.6.1` 客机本地预测 + 30Hz 节流同步逻辑尚待更多联机实测 |
| 其他游戏版本 / XGP（Microsoft Store）版 | **未测试**（不保证兼容） |

---

## 安装步骤（两种方式任选其一）

安装前请**完全退出游戏**（确认 `Astro.exe` 与 `Astro-Win64-Shipping.exe` 均已结束）。

### 方式 A：手动 3 步安装（推荐，零脚本）

1. **安装前置框架 RE-UE4SS `v4.0.0`**（本仓库不包含任何 UE4SS 第三方二进制文件）：
   - 前往 **[RE-UE4SS v4.0.0 发布页](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0)**，下载 **`UE4SS_v4.0.0.zip`**（不要下载 `zDEV-` 开发版）。
   - 将压缩包中的 `dwmapi.dll` 和 `ue4ss\` 文件夹解压到游戏目录：
     ```text
     <Astroneer 安装目录>\Astro\Binaries\Win64\
     ```
   - > 目录定位方式：在 Steam 库中右键 **ASTRONEER** → **管理** → **浏览本地文件**，再进入 `Astro\Binaries\Win64\`（目录下应能看到 `Astro-Win64-Shipping.exe`）。

2. **修改 2 行配置（避免 UE 4.27 闪退）**：
   - 用记事本打开 `Astro\Binaries\Win64\ue4ss\UE4SS-settings.ini`，把 `[EngineVersionOverride]` 下的这两行补上：
     ```ini
     [EngineVersionOverride]
     MajorVersion = 4
     MinorVersion = 27
     ```
   - 其余配置保持默认即可（`v4.0.0` 默认已关闭 `bUseUObjectArrayCache`）。

3. **放入本插件**：
   - 前往本仓库 **[Releases 页面](https://github.com/c-jj55/Astroneer-SphericalFlatten/releases)** 下载最新发布的纯插件压缩包并解压。
   - 将里面的 `ue4ss\` 文件夹（以及可选的 `StartOverlay.vbs`）复制合并到同一个 `Astro\Binaries\Win64\` 目录。

### 方式 B：一键辅助脚本（可选，免找目录 / 免手改配置）

1. 前往 **[RE-UE4SS v4.0.0 发布页](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0)** 下载 **`UE4SS_v4.0.0.zip`**（不要下载 `zDEV-` 开发版），**不用手动解压**，直接放到本插件解压后的文件夹里（若此前已装过 UE4SS 可跳过）。
2. 双击本插件文件夹里的 **`Install.bat`**，按提示回车确认即可：
   - 自动定位 Steam 游戏目录（找不到时支持直接拖入文件夹路径）；
   - 自动解压同目录下的 `UE4SS_v4.0.0.zip`（如已存在 `UE4SS-settings.ini` 会跳过覆盖）；
   - 仅精准写入 `MajorVersion = 4` 与 `MinorVersion = 27`（保留其余设置，首次修改自动备份为 `UE4SS-settings.ini.bak`）；
   - 复制本插件，并询问是否同时安装可选状态浮窗 `StartOverlay.vbs`。

> `Install.bat` 与 `Install.ps1` 为纯明文开源脚本，无任何联网行为。若杀软拦截或你不放心脚本，直接改用**方式 A** 手动解压即可。

<details>
<summary>点击核对安装完成后的目录结构（可选）</summary>

```text
Astro\Binaries\Win64\
├── dwmapi.dll
├── StartOverlay.vbs                （可选，不需要浮窗可不放）
└── ue4ss\
    └── Mods\
        └── SphericalFlatten\
            ├── enabled.txt
            ├── overlay.ps1         （浮窗脚本，随 StartOverlay.vbs 使用）
            └── Scripts\
                └── main.lua
```

> 插件自带 `enabled.txt`，UE4SS 会自动识别加载，无需再修改 `ue4ss\Mods\mods.txt`（若习惯统一用 `mods.txt` 管理，请先删除 `enabled.txt`，避免热重载时重复加载）。

</details>

---

## 快速上手与快捷键

### 游戏内基本用法

1. 掏出地形工具，按住原版整平键（默认 `Ctrl`）进入整平模式。
2. 按 **`Insert`** 开启球面整平，此时直接按住左键拖拽即可沿当前球面水平铺开。
3. 如需整片基地严格保持同一海拔：将笔刷对准基准地面按一下 **`Home`** 锁定半径 `R`，之后松手续接或换位置铺地都会对齐到同一球面高度；再次按 **`Home`** 解除锁定。
4. **（可选）启用顶部状态浮窗**：双击 `Astro\Binaries\Win64\StartOverlay.vbs` 无黑框启动。建议将游戏显示模式设为 **「无边框窗口 / 窗口全屏」** 以避免被独占全屏遮挡；退出时右键右下角系统托盘图标 → **退出状态浮窗**。

### 快捷键一览

| 快捷键 | 功能 | 说明 |
| :--- | :--- | :--- |
| **`Insert`** | 开启 / 关闭球面整平 | 默认关闭；关闭时或处于挖土 / 堆土 / 喷漆模式时，自动放行原版地形逻辑 |
| **`Home`** | 锁定 / 解锁基准海拔半径 `R` | 对准基准地面按一次锁定，松手续接或跨区施工零台阶对齐；再按解除 |
| **`PageUp`** | 导出反射诊断日志 | 排错时使用，输出至 `ue4ss\Mods\SphericalFlatten\SphericalFlatten_dump.log` |
| **`Ctrl + R`** | 热重载 Lua 脚本 | 开发者调试用（需手动在 `UE4SS-settings.ini` 中开启 `EnableHotReloadSystem = 1`，普通玩家无需修改） |

---

## 联机使用说明

本插件不修改 `.pak` 资源包与存档结构，完全走游戏原生体素与网络同步链路：

- **仅房主安装，队友不装**：房主可正常使用球面整平，队友无需安装任何文件，即可实时看到同步后的平滑球面地形。
- **房主与队友都需要使用**：需要操作球面整平的队友在自己本地同步安装 **UE4SS + 本插件** 即可。
- **仅客机安装、房主未装**：由于同步走游戏原生 RPC，理论上客机侧可独立生效，但受房主版本与网络延迟影响较大，建议在正式存档前先建小存档自测。
- **双端适配逻辑**：插件通过 `HasAuthority()` 自动识别身份——
  - **单人 / 房主**：直接调用 `AstroGameState:DoDeformation`。
  - **联机客机**：先在本地调用 `DoDeformation` 进行**实时预测渲染**（保证客机视角即时反馈），再通过 **30Hz 节流 + 重入防重发包保护** 同步至房主权威端。
  - > **说明**：`v0.6.1` 的客机本地预测与节流逻辑刚完成修复，**尚待更多多人联机环境实测**；若客机出现回弹或同步异常，欢迎按下方日志要求反馈。

---

## 常见问题（FAQ）

- **按 `Insert` 没有任何反应？**
  1. 确认游戏已正常加载 UE4SS（检查 `Astro\Binaries\Win64\ue4ss\UE4SS.log` 是否随本次启动更新）。
  2. 确认当前处于整平模式（`Ctrl`），非整平模式下插件不会接管笔刷。
  3. 检查键盘是否处于 `Fn` 锁或输入法拦截状态。
- **启动浮窗没显示，或进游戏后看不到？**
  - 请将游戏画面设为 **无边框窗口 / 窗口全屏**；独占全屏模式下系统顶置窗口通常会被覆盖。
- **换了星球或重进存档后海拔不对？**
  - 插件已内置跨星球自动解锁与 100 米差值熔断；如遇异常，手动按一次 `Home` 解除锁定后重新贴地采样即可。
- **与其他 Mod 或工具的兼容性如何？**
  - **`.pak` 资源类 Mod**（如画质、背包、堆叠、配方等）：本插件不改 `.pak` 与存档结构，正常兼容。
  - **其他 UE4SS 脚本 / 蓝图 Mod**：大多兼容（`Install.bat` 不会覆盖原有 `UE4SS-settings.ini` 与 `mods.txt`；仅需留意其他 Mod 是否同样占用了 `Insert` / `Home` / `PageUp` 热键）。
  - **同类地形枪 / 整平功能修改器**（其他接管 `DeformTool` 的 Mod 或修改器中的地形刷选项）：会争抢地形参数导致冲突，请勿同时开启。
  - **同名 `dwmapi.dll` 注入工具**（如部分 ReShade / 代理加载器）：存在代理 DLL 文件名冲突。
- **长时间游玩（尤其是联机房主连续玩数小时）偶发闪退怎么降低概率？**
  - `v0.6.1` 已移除全局 `NotifyOnNewObject` 监听、精简冗余 Hook 并将热路径改为 `O(1)` 缓存直读。
  - 若你**未安装其他依赖蓝图或控制台的 UE4SS Mod**（仅使用本插件），可在完全退出游戏后打开 `ue4ss\Mods\mods.txt`，将本插件用不到的自带工具 `CheatManagerEnablerMod`、`ConsoleCommandsMod`、`ConsoleEnablerMod`、`BPML_GenericFunctions`、`BPModLoaderMod` 改为 `0`（**保留 `Keybinds : 1` 勿关**，快捷键依赖它），并在 `ue4ss\UE4SS-settings.ini` 中将 `HookProcessLocalScriptFunction` 设为 `0`，可进一步减少 UE4SS 底层全局拦截开销。

---

## 彻底卸载与还原纯净版

先**完全退出游戏**，按需要删除对应文件即可：

- **仅卸载本插件（保留 UE4SS）**：
  - 删除 `Astro\Binaries\Win64\StartOverlay.vbs`
  - 删除 `Astro\Binaries\Win64\ue4ss\Mods\SphericalFlatten\` 整个文件夹
  - 若曾在 `ue4ss\Mods\mods.txt` 中手动添加条目，一并删除 `SphericalFlatten : 1`
- **连同 UE4SS 彻底还原纯净原版**：
  - 删除 `Astro\Binaries\Win64\dwmapi.dll`
  - 删除 `Astro\Binaries\Win64\StartOverlay.vbs`
  - 删除 `Astro\Binaries\Win64\ue4ss\` 整个文件夹

---

## 重要提示与问题反馈

- **使用前请备份存档**：本插件不修改存档格式，卸载后无格式残留，但整平产生的地形改动会正常写入存档；使用任何运行时插件前仍建议先手动备份（Steam 版存档通常位于 `%LocalAppData%\Astro\Saved\SaveGames\`）。
- **杀毒软件 / Windows Defender 误报说明**：
  - `dwmapi.dll`（UE4SS 代理加载 DLL）、`Install.bat` / `Install.ps1`（可选辅助安装脚本）以及 `StartOverlay.vbs` / `overlay.ps1`（可选状态浮窗脚本）较容易触发 Windows Defender 或第三方杀软的启发式拦截。
  - 本仓库中的全部 `.lua`、`.ps1`、`.bat`、`.vbs` 源码均以纯文本公开，无混淆、无联网逻辑，可直接打开审查；确认信任后按需加入白名单即可，不放心脚本也可直接使用方式 A 手动安装并省略 `StartOverlay.vbs`。
- **反馈 Bug 请附带日志**：如遇闪退或异常，提 Issue 时请注明游戏版本号、单机/联机身份，并附上以下日志：
  - `Astro\Binaries\Win64\ue4ss\Mods\SphericalFlatten\SphericalFlatten.log`
  - `Astro\Binaries\Win64\ue4ss\UE4SS.log`
  - （如有反射报错）按 `PageUp` 后生成的 `SphericalFlatten_dump.log`

---

## 维护声明与开源协议

- **维护声明**：本项目由 **AI 辅助开发**，源于个人自用需求，属于**个人自用、随缘维护**性质，不承诺永久跟进《Astroneer》后续大版本更新。如游戏更新后失效或你有改进方案，欢迎自行 **Fork** 或提交 **Pull Request**。
- **开源协议**：基于 [MIT License](LICENSE) 开源发布。
- **致谢**：感谢 [RE-UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) 提供的 Unreal Engine 运行时脚本框架。
