# Astroneer - Spherical Flatten (`v0.9.1`)

> **English:** A lightweight **UE4SS Lua mod** for *Astroneer* that flattens terrain along each planet's true curvature instead of a flat tangent plane. Features altitude lock (`Home`), vanilla soil use with optional free-soil mode, instant auto-detected **EN / ZH** in-game toasts & UI sounds, custom keys (`config.lua`), and multiplayer support (**host verified; client tested in 2-player Steam co-op**). Requires [RE-UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) (not bundled). Full English page & manual download also available on **[Nexus Mods](https://www.nexusmods.com/astroneer/mods/261)**.

## 效果展示

### 大面积等高球面基地实拍

![大面积等高球面整平基地实景](docs/showcase.jpg)

> 早期版本实拍：锁定高度后大范围连续铺平的基地广场，地面顺着星球自然曲率延展，零起坡、零台阶。（现版本已改用游戏自带的原生提示气泡与轻音效，不再需要图中的顶部外部浮窗。）

### 原版切面整平 vs 球面整平对比（2× 加速）

<p align="center">
  <img src="docs/demo.gif" width="420" alt="原版切面整平 vs 球面整平对比演示">
</p>

> 前半段为原版整平（沿切面越铺越高形成斜坡）；按 `Insert` 开启球面整平并锁高后，后半段贴合星球曲率平整铺开。

---

## 为什么做这个插件？

原版《Astroneer（异星探险家）》里，大面积平地一直挺折腾人：

- **原版整平（`Ctrl`）**：拉出来的是直板切平面，星球是圆的，拉远了必然越铺越翘、变成斜坡。
- **对齐模组（Alignment Mod）**：只在落笔那一瞬对齐球心，拖出去还是直面，松手续接容易起台阶。
- **整平块（Leveling Block）**：受限于固定网格朝向，只有南北极和赤道 4 个传送网关正中心才真正水平，别处放了还是歪。
- **老式 CE 修改表**：依赖固定内存地址，游戏一更新就容易失效，还得额外开修改器。

开启本插件后，整平笔刷会实时贴合当前星球的真实曲率：

- **连续球面整平**：绕着星球一直铺也能保持垂直重力，告别“越铺越歪”。
- **一键锁定海拔（`Home`）**：锁高后松手、绕开平台或走到基地另一端，都能按同一高度无缝衔接。
- **不改 `.pak`、不改存档格式、免开 CE**：纯 Lua 脚本，不依赖固定内存地址（小更新不易失效）；卸载无格式残留；挖土 / 堆土 / 喷漆模式自动放行；默认铺出原版标准硬度的泥土，并支持沿用地形分析仪或创造模式当前已激活的地表颜色。
- **原版土壤消耗（可切免土模式）**：默认和原版一样填坑耗土、削坡攒土并顺带采矿（没土时只削高不填低）；想大面积无消耗平地时，可在 `config.lua` 关掉或绑个快捷键随时切。
- **防误操作保护**：换星球或退回主菜单切换存档时自动重置开关与旧锁定高度；准星指向天空时不误改地面；当前位置与锁定高度相差超过 **100 米**时自动拦截，避免顺手把地形拉坏。
- **原生气泡与音效 + 自动中英文**：直接复用游戏自带的顶部提示气泡和官方 UI 轻音效，即时切换不排队、支持独占全屏，自动跟随游戏语言显示中文或英文。
- **极简 `config.lua` 配置**：6 项纯文本开关，改快捷键、切提示语言、开关土壤消耗都在一个文件里。

---

## 实测环境

| 项目 | 说明 |
| :--- | :--- |
| 游戏版本 | **Steam `1.47.12.0 Shipping`**（Unreal Engine `4.27`） |
| 运行框架 | **RE-UE4SS `v4.0.0`**（需单独下载，本仓库不打包第三方二进制） |
| 测试覆盖 | 核心球面整平、土壤消耗及免土切换已在作者与朋友的两台 Windows Steam 电脑完成双人联机（房主 + 客机）基础实测；标准泥土硬度与取色兼容、双语原生气泡、切档与热重载状态重置及自定义配置均已在作者本机实测通过 |
| 联机状态 | **房主稳定可用**（队友免装即可看到同步地形）；**客机端已在双人 Steam 联机下实测可用**（`v0.9.1` 改善了客机整平同步与免土模式兼容），目前测试规模仍较轻量，跨网高延迟或多人大档建议先开小档体验 |
| 其他平台 | 其他版本号与 **XGP（Microsoft Store）版未测试**，不保证兼容 |

---

## 安装步骤（任选其一）

安装前请先**完全退出游戏**（确认 `Astro.exe` 与 `Astro-Win64-Shipping.exe` 均已结束）。

### 方式 A：一键辅助脚本（推荐，免找目录 / 免手改配置）

1. 前往 **[RE-UE4SS v4.0.0 发布页](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0)** 下载 **`UE4SS_v4.0.0.zip`**（不要下 `zDEV-` 开发版），**不用解压**，直接放到本插件解压后的文件夹里（已装过 UE4SS 可跳过）。
2. 双击 **`Install.bat`**，按提示回车确认即可：
   - 自动定位 Steam 游戏目录（找不到时支持直接把游戏文件夹拖进窗口）；
   - 自动解压同目录下的 `UE4SS_v4.0.0.zip`（不会覆盖已有 `UE4SS-settings.ini`）；
   - 仅精准写入 `MajorVersion = 4` 与 `MinorVersion = 27`（首次修改自动备份为 `.bak`）；
   - 部署插件本体，升级时**自动保留你改过的 `config.lua`**，并清理早期版本的旧浮窗残留文件。

> `Install.bat` 与 `Install.ps1` 均为纯明文开源脚本，无联网行为。若被杀软拦截或不放心脚本，直接用**方式 B** 手动装即可。

### 方式 B：手动 3 步安装（备选，零脚本）

1. **安装 RE-UE4SS `v4.0.0`**：
   - 下载 **[`UE4SS_v4.0.0.zip`](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0)**（勿选 `zDEV-`），将里面的 `dwmapi.dll` 和 `ue4ss\` 解压到：
     ```text
     <Astroneer 安装目录>\Astro\Binaries\Win64\
     ```
     > Steam 库右键 **ASTRONEER** → **管理** → **浏览本地文件** → 进入 `Astro\Binaries\Win64\`（能看到 `Astro-Win64-Shipping.exe`）。
2. **改 2 行版本配置（防 UE 4.27 闪退）**：
   - 用记事本打开 `Astro\Binaries\Win64\ue4ss\UE4SS-settings.ini`，把 `[EngineVersionOverride]` 下的这两行填上（其余保持默认）：
     ```ini
     [EngineVersionOverride]
     MajorVersion = 4
     MinorVersion = 27
     ```
3. **放入本插件**：
   - 从 **[Releases 页面](https://github.com/c-jj55/Astroneer-SphericalFlatten/releases)** 下载最新版压缩包解压，把里面的 `ue4ss\` 复制合并到同一个 `Astro\Binaries\Win64\` 目录即可（自带 `enabled.txt` 自动启用，无需改 `mods.txt`）。

<details>
<summary>核对安装后的目录结构（可选）</summary>

```text
Astro\Binaries\Win64\
├── dwmapi.dll
└── ue4ss\
    └── Mods\
        └── SphericalFlatten\
            ├── config.lua
            ├── enabled.txt
            └── Scripts\
                └── main.lua
```

</details>

### 从旧版升级（`v0.6.x ~ v0.9.0` → `v0.9.1`）

无需重装 UE4SS。先**完全退出游戏**（若曾开启 `v0.6.x` 外部浮窗也一并关掉）：

- **一键升级**：下载新版解压，双击 **`Install.bat`** 回车即可，会自动保留原有 `config.lua` 并清理旧版浮窗文件。
- **手动覆盖**：用新版 `ue4ss\` 覆盖到 `Astro\Binaries\Win64\`（**改过 `config.lua` 请先备份或跳过该文件**）。从 `v0.6.x` 升级可顺手删掉旧文件：`StartOverlay.vbs`、`overlay.ps1`、`status.txt`。
- **老玩家留意（`v0.8.x` 及更早版本升级）**：`v0.9.0` 升 `v0.9.1` 配置完全兼容无需改动；如果你是从 `v0.8.x` 或更早版本直接升上来的，保留旧 `config.lua` 后默认会改为**按原版消耗与收集土壤**。想继续像以前一样免土壤铺地的话，打开 `config.lua` 在 `return { ... }` 里补一行 `consumeSoil = false,` 就行（想在游戏里按键随时切，再加一行 `soilToggleKey = "END",`）。

---

## 快速上手与自定义

### 基本操作

1. 掏出地形工具，按住原版整平键（默认 `Ctrl`）进入整平模式。
2. 按 **`Insert`** 开启 / 关闭球面整平（默认关闭），开启后直接拖拉即可沿球面铺平。
3. 需要整片基地保持同一高度时，瞄准基准地面按 **`Home`** 锁定海拔，再按一次 **`Home`** 解除锁定。

| 默认快捷键 | 功能 | 说明 |
| :--- | :--- | :--- |
| **`Insert`** | 开关球面整平 | 关闭时，或处于挖土 / 堆土 / 喷漆模式时，自动走原版逻辑 |
| **`Home`** | 锁定 / 解锁基准海拔 | 锁高后松手续接或跨区施工零台阶对齐 |

### 自定义按键与语言（`config.lua`）

用记事本打开 `Astro\Binaries\Win64\ue4ss\Mods\SphericalFlatten\config.lua` 即可修改（改错或误删会自动回退默认值）：

- `language`：`"auto"`（跟随游戏语言自动中/英）、`"zh"` 或 `"en"`
- `toggleKey`：开关球面整平按键（默认 `"INS"`）
- `lockRadiusKey`：锁高 / 解锁按键（默认 `"HOME"`）
- `dumpKey`：排错诊断导出按键（默认 `"PAGE_UP"`，设为 `""` 或 `false` 可彻底关闭防误触）
- `consumeSoil`：`true`（默认，按原版填坑耗土、削坡攒土并顺带采矿）或 `false`（免土壤模式，不耗土不攒土，也不吸沿途杂矿）
- `soilToggleKey`：游戏内切换土壤模式的快捷键（默认 `""` 不绑键防误触，需要时可填 `"END"` 等单键）

> 支持常见单键别名（如 `Insert`、`Delete`、`PageUp`、`PageDown`、`Enter`、数字 `0`~`9`、`F1`~`F12` 及小键盘），**请避开原版占用的 `F6` / `F7`**。改完重启游戏生效；若你在 `UE4SS-settings.ini` 开启了 `EnableHotReloadSystem = 1`，也可游戏内按一次 `Ctrl + R` 热重载（重载后会弹出提示气泡并将球面整平重置为关闭，按 `Insert` 重新开启即可）。

---

## 联机说明

- **仅房主安装，队友不装（推荐）**：房主可正常使用球面整平，队友什么都不用装，也能实时看到平滑同步的球面地形。
- **房主与队友都想使用**：需要球面整平的队友在自己本地也装好 UE4SS + 本插件即可。
- **客机端（已做双人基础实测）**：`v0.9.1` 优化了客机连入房间时的本地即时响应、地形同步以及耗土 / 免土模式配合，已在两台 Steam 电脑双人联机下实测可用（即使房主未装插件也可配合）；不过目前仅做过双人轻量测试，受房主网络波动影响时表现可能不如单人 / 房主顺滑，正式大档使用前仍建议先备份存档或开小档试一下。

---

## 注意事项与常见问题

- **使用前先备份存档**：整平后的地形改动会正常写入存档，使用任何插件前都建议顺手备份（Steam 存档通常在 `%LocalAppData%\Astro\Saved\SaveGames\`）。
- **土壤罐与采矿规则**：默认开启土壤消耗——生存模式下填低处扣土壤罐、削高处往罐里攒土并顺带采集表层矿物与有机；背包没带罐子或土用光时，只能削平高处攒土，不会凭空填平坑洼（创造模式不受限制）。若想无消耗铺广场、也不想沿途把有机和杂矿吸满背包，在 `config.lua` 里把 `consumeSoil` 改成 `false`（或给 `soilToggleKey` 绑个键在游戏内切换）即可。
- **地形分析仪配色小技巧**：装上吸满颜色并开启的地形分析仪时，若中途普通挖过土，先关闭球面整平，用原版 `Ctrl`（整平）或 `Alt`（堆土）轻点一下地面刷出颜色，再按 `Insert` 开启球面整平即可继续铺出对应彩色。
- **按 `Insert` 没反应？** 确认游戏启动后 `ue4ss\UE4SS.log` 有更新、已按住 `Ctrl` 处于整平模式，并检查输入法或键盘 `Fn` 锁。若换星或切档后高度异常，手动按一次 `Home` 解锁重采样即可。
- **兼容性**：正常兼容 `.pak` 类 Mod 与多数其他 UE4SS Mod（留意按键冲突）；请勿与其他修改地形工具整平逻辑的 Mod/修改器同时开启；`dwmapi.dll` 可能与同名代理注入工具（如部分 ReShade 配置）冲突。
- **长时间联机房主**：UE4SS 在 UE 4.27 上连续挂房几小时偶尔可能闪退，平时多上下载具或进庇护所顺手存个盘即可。
- **杀软误报**：UE4SS 的 `dwmapi.dll` 及可选安装脚本较易触发杀软启发式提醒。本插件所有源码均纯文本公开、无混淆无联网，核对放心后加白名单即可，不放心脚本可走方式 B 手动安装。

<details>
<summary>彻底卸载 / 反馈 Bug 与排错日志（点击展开）</summary>

- **仅卸载本插件**：完全退出游戏后，删除 `Astro\Binaries\Win64\ue4ss\Mods\SphericalFlatten\` 文件夹即可。
- **连同 UE4SS 彻底还原纯净原版**：再一并删除 `Astro\Binaries\Win64\dwmapi.dll` 与 `Astro\Binaries\Win64\ue4ss\` 文件夹。
- **反馈 Bug**：提 Issue 时请注明游戏版本、单人 / 房主 / 客机身份，并附上以下日志：
  - `Astro\Binaries\Win64\ue4ss\Mods\SphericalFlatten\SphericalFlatten.log`
  - `Astro\Binaries\Win64\ue4ss\UE4SS.log`
  - 若遇到游戏更新后失效或异常，可在游戏内按 **`PageUp`** 生成 `SphericalFlatten_dump.log` 一并附上。

</details>

---

## 维护声明与致谢

- **作者与协作**：[@c-jj55](https://github.com/c-jj55)，本项目由 **AI 辅助开发**（Antigravity & Gemini）完成，全部代码纯文本公开并已在实机验证。
- **随缘维护**：源于个人自用需求，不承诺第一时间跟进《Astroneer》后续大版本更新；若失效或你有更好的想法，欢迎直接 **Fork** 或提 **PR**。
- **开源与致谢**：基于 [MIT License](LICENSE) 开源；感谢 [RE-UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) 提供运行时脚本框架；感谢 Nexus Mods 玩家 **Kotbuz**（反馈并协助定位 `v0.8.1` 地形硬度与材质问题）与 **alpe12**（建议 `v0.9.0` 土壤消耗与免土切换选项）。
