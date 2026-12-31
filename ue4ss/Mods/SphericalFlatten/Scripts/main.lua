-- SphericalFlatten: 《Astroneer（异星探险家）》连续等高球面整平插件
-- 目标版本: 1.47.12.0 Shipping (UE 4.27) / UE4SS v4.0.0
-- 运行方式: 支持单人 / 联机房主 / 联机客机本地加载（仅房主安装时队友零安装亦可见同步地形），不修改游戏资源包与存档格式。
--
-- 默认热键（可在上层目录 config.lua 中自定义）:
--   Insert (INS)  开关连续等高球面整平（默认关闭）
--   Home          锁定/解锁当前基准海拔半径 R
--   PageUp        导出 DeformTool / AstroPlayerController / SolarBody / DeformationParamsT2 反射诊断日志
--   (可选)        可在 config.lua 中调整 consumeSoil 开关免土壤模式，或为 soilToggleKey 绑定切换热键
--   Ctrl+R        UE4SS 热重载 Lua 脚本（需在 UE4SS-settings.ini 开启 EnableHotReloadSystem = 1）

local MOD_NAME = "SphericalFlatten"
local MOD_VERSION = "0.9.1"

-- 客机联机 RPC 节流间隔（约 30Hz）、跨星球安全熔断阈值（100m = 10000cm）与日志轮转阈值（512KB）
local CLIENT_SUBMIT_INTERVAL = 0.033
local MAX_ALTITUDE_DELTA_CM = 10000.0
local MAX_LOG_SIZE_BYTES = 512 * 1024

-- 从 Astro-Win64-Shipping.exe 静态提取确认的官方 EAstroColor 枚举值
local ASTRO_COLOR = {
    AstroBlue    = 3,
    SilverGray   = 9,
    GoldenYellow = 10,
    AlertRed     = 11,
    GoGreen      = 12,
    SafetyOrange = 14,
    OxygenBlue   = 15,
}

-- 从 Astro-Win64-Shipping.exe 提取的官方原生 UI Wwise 音效事件名
local ASTRO_SOUND = {
    Enable  = "play_ui_compass_open",
    Disable = "play_ui_compass_close",
    Lock    = "play_ui_compass_nav_add",
    Unlock  = "play_ui_compass_nav_remove",
    Alert   = "play_sym_failed",
}

-- 顶部单次加载 UEHelpers，避免热路径反复 require
local UEHelpers = nil
do
    local okH, mod = pcall(require, "UEHelpers")
    if okH and mod then
        UEHelpers = mod
    end
end

-- 前向声明（供 GetPlanetCenter / HandlePlanetChange 在切换星球时安全更新提示）
local ShowNativeToast
local ShowLocalizedToast

-- 动态定位 Mod 根目录，确保日志文件稳定落在 ue4ss/Mods/SphericalFlatten/ 下
local function ResolveModDir()
    local ok, info = pcall(debug.getinfo, 1, "S")
    if ok and info and type(info.source) == "string" then
        local src = info.source
        if src:sub(1, 1) == "@" then
            src = src:sub(2)
        end
        src = src:gsub("/", "\\")
        local scriptsDir = src:match("^(.*\\)[^\\]+$")
        if scriptsDir then
            local modDir = scriptsDir:match("^(.*\\)[Ss]cripts\\$")
            if modDir then
                return modDir
            end
            return scriptsDir
        end
    end
    return "ue4ss\\Mods\\SphericalFlatten\\"
end

local MOD_DIR = ResolveModDir()
local LOG_PATH = MOD_DIR .. "SphericalFlatten.log"
local DUMP_PATH = MOD_DIR .. "SphericalFlatten_dump.log"
local CONFIG_PATH = MOD_DIR .. "config.lua"

-- 默认用户配置（6 项极简参数）
local DEFAULT_CONFIG = {
    language = "auto",
    toggleKey = "INS",
    lockRadiusKey = "HOME",
    dumpKey = "PAGE_UP",
    consumeSoil = true,
    soilToggleKey = "",
}

-- 运行时生效配置（由 LoadUserConfig 在纯 Lua 阶段填充，不触碰 UE UObject）
local Config = {
    language = DEFAULT_CONFIG.language,
    toggleKeyName = DEFAULT_CONFIG.toggleKey,
    toggleKeyDisplay = "Insert",
    toggleKeyCode = nil,
    lockRadiusKeyName = DEFAULT_CONFIG.lockRadiusKey,
    lockRadiusKeyDisplay = "Home",
    lockRadiusKeyCode = nil,
    dumpKeyName = DEFAULT_CONFIG.dumpKey,
    dumpKeyDisplay = "PageUp",
    dumpKeyCode = nil,
    consumeSoil = DEFAULT_CONFIG.consumeSoil,
    soilToggleKeyName = DEFAULT_CONFIG.soilToggleKey,
    soilToggleKeyDisplay = "Disabled",
    soilToggleKeyCode = nil,
    warnings = {},
}

-- 全局状态（使用表收拢，便于热重载时清晰重置）
local State = {
    enabled = false,           -- Insert 总开关
    consumeSoil = DEFAULT_CONFIG.consumeSoil, -- 是否遵循原版泥土消耗与收集
    radiusLocked = false,      -- Home 是否锁定基准海拔
    lockedRadius = nil,        -- 锁定的球心距离 R（厘米，UE 单位）
    strokeRadius = nil,        -- 单笔划临时基准半径 R
    lastDeformClock = 0,       -- 上次整平调用的 os.clock()，用于未锁高时超时自动新起笔划
    lastAimLocation = nil,     -- 最近一次采集到的地形工具目标点 {X, Y, Z}
    lastAimClock = 0,          -- 最近目标点时间戳
    lastIdleSampleClock = -10, -- 关闭态/非整平态低频解包采样时间戳（0.15s，直击高频 p:get() GC 压力）
    lastPlanetCenter = nil,        -- 最近缓存的球心 {X, Y, Z}
    lastPlanetName = nil,          -- 最近所在星球名称
    lastPlanetAddr = nil,          -- 最近所在星球 UObject 地址缓存（消除每帧 GetFullName 字符串拼接）
    lastPlanetRefreshClock = -10,  -- 上次读取星球球心坐标的时间戳
    brushMaterialStale = false,    -- 跨星球/切档后暂不信任旧星球残留的 BrushMaterialIndex，待原版操作刷新后恢复
    staleBrushMaterialValue = nil, -- 跨星前残留的旧材质索引值（用于识别创造模式选色切换后解除残留锁定）
    lastPlanetScanClock = -10,     -- GetPlanetCenter 兜底 FindAllOf 冷却时间戳（0.5s）
    inSelfDeformCall = false,      -- 主动调用 DoDeformation / ServerDoDeformation 重入守卫
    sawServerRpcInThisCall = false, -- 客机预测时检测游戏内部是否已自动发送 ServerDoDeformation
    clientOverrideRpcPawn = nil,    -- 客机免土壤模式下供 ServerDoDeformation Pre-Hook 原地替换为 pawn 的临时引用（调用后即清零）
    lastRpcInstOverrideOk = nil,    -- 调试标记：记录最近一次客机免土壤 RPC 的 Instigator 替换结果
    lastClientSubmitClock = 0,     -- 客机 30Hz 节流时间戳
    lastFuseWarnClock = 0,         -- 100m 熔断警告限频时间戳
    lastErrorLogClock = -10,       -- 主动变形失败日志限频时间戳（2.0s）
    dumpedToolHitOnce = false,     -- 是否已经打印过一次 toolHit (FHitResult) 实际字段
    cachedPC = nil,                -- O(1) 缓存的本地 PlayerController（每次使用前 IsValid 校验）
    cachedGameState = nil,         -- O(1) 缓存的 AstroGameState（每次使用前 IsValid 校验）
    lastGameStateName = nil,       -- 上次观测到的 GameState 全名（无 NotifyOnNewObject 检测切档）
    gameStateWasInvalidated = false, -- 旧 GameState 失效标记（重建后自动重置星球与锁高状态）
    deformStructInspected = false, -- 是否已经检查过 /Script/Terrain2.DeformationParamsT2 字段结构
    deformStructFields = {},       -- 字段名 -> 类型名映射（仅填充真实存在的字段，防 UE4SS 报错）
    deformStructFieldCount = 0,    -- 探测到的真实字段数量
    deformSeq = 0,                 -- 主动调用 DoDeformation 的递增序列号
    lastActiveDeformClock = 0,     -- 上次主动调用 DoDeformation 的时间戳（用于估算 dt）
    activeDeformLogCount = 0,      -- 调试计数：记录前 10 次主动 DoDeformation 调用详情
    lastKeyClock = {},             -- 热键防抖时间戳表（250ms）
    hooksRegistered = {},          -- 已成功注册的 Hook 映射表
    toastStatics = nil,            -- 缓存 /Script/Astro.Default__AstroNotificationStatics
    toastDbProbed = false,         -- 是否已探查过 AstroNotificationDatabase 图标
    toastDefaultIcon = nil,        -- 从通知数据库借用的现成合法图标 UObject（可选）
    toastLogCount = 0,             -- 调试计数：记录前 10 次原生 Toast 发送状态
    i18nLib = nil,                 -- 缓存 /Script/Engine.Default__KismetInternationalizationLibrary
    lastDetectedLang = nil,        -- 上次自动探测到的游戏语言（"zh" / "en"）
}

-- 从可执行文件静态提取确认的 EDeformType 枚举值
local DEFORM_TYPE_NAMES = {
    [0]  = "Subtract",
    [1]  = "Add",
    [2]  = "Flatten",
    [3]  = "ColorPick",
    [4]  = "ColorPaint",
    [5]  = "CountCreative",
    [6]  = "Crater",
    [7]  = "FlattenSubtractOnly",
    [8]  = "FlattenAddOnly",
    [9]  = "TrueFlatStamp",
    [10] = "PlatformSurface",
    [11] = "RevertModifications",
    [12] = "ClearDecorators",
    [13] = "Count",
}

local FLATTEN_OPS = {
    [2] = true, -- EDeformType::Flatten
    [7] = true, -- EDeformType::FlattenSubtractOnly
    [8] = true, -- EDeformType::FlattenAddOnly
}

local STROKE_IDLE_RESET_SEC = 0.65

-- ============================================================
-- 日志工具
-- ============================================================
-- 日志超过阈值时自动轮转为 .old，避免无限追加
local function RotateLogIfNeeded()
    pcall(function()
        local f = io.open(LOG_PATH, "rb")
        if not f then return end
        local size = f:seek("end")
        f:close()
        if type(size) == "number" and size > MAX_LOG_SIZE_BYTES then
            local oldPath = LOG_PATH .. ".old"
            pcall(os.remove, oldPath)
            pcall(os.rename, LOG_PATH, oldPath)
        end
    end)
end

local function AppendFile(path, line)
    local ok, f = pcall(io.open, path, "a")
    if ok and f then
        f:write(line, "\n")
        f:close()
    end
end

local function Log(msg, consoleMsg)
    local ts = os.date("%Y-%m-%d %H:%M:%S")
    local fileLine = string.format("[%s] [%s] %s", ts, MOD_NAME, tostring(msg))
    AppendFile(LOG_PATH, fileLine)
    -- 控制台输出使用 ASCII 文本以防 Windows 代码页乱码
    print(string.format("[%s] %s\n", MOD_NAME, tostring(consoleMsg or msg)))
end

-- ============================================================
-- 用户配置加载（纯 Lua，兼容 UTF-8 BOM + 沙箱隔离）
-- ============================================================
local KEY_ALIASES = {
    INSERT = "INS",
    DELETE = "DEL",
    PAGEUP = "PAGE_UP",
    PGUP = "PAGE_UP",
    PRIOR = "PAGE_UP",
    PAGEDOWN = "PAGE_DOWN",
    PGDN = "PAGE_DOWN",
    NEXT = "PAGE_DOWN",
    ENTER = "RETURN",
    ESC = "ESCAPE",
    CAPSLOCK = "CAPS_LOCK",
    NUMLOCK = "NUM_LOCK",
    SCROLLLOCK = "SCROLL_LOCK",
    PRINTSCREEN = "PRINT_SCREEN",
    PRTSC = "PRINT_SCREEN",
    LEFT = "LEFT_ARROW",
    RIGHT = "RIGHT_ARROW",
    UP = "UP_ARROW",
    DOWN = "DOWN_ARROW",
    ["0"] = "ZERO",
    ["1"] = "ONE",
    ["2"] = "TWO",
    ["3"] = "THREE",
    ["4"] = "FOUR",
    ["5"] = "FIVE",
    ["6"] = "SIX",
    ["7"] = "SEVEN",
    ["8"] = "EIGHT",
    ["9"] = "NINE",
    NUM0 = "NUM_ZERO",
    NUM1 = "NUM_ONE",
    NUM2 = "NUM_TWO",
    NUM3 = "NUM_THREE",
    NUM4 = "NUM_FOUR",
    NUM5 = "NUM_FIVE",
    NUM6 = "NUM_SIX",
    NUM7 = "NUM_SEVEN",
    NUM8 = "NUM_EIGHT",
    NUM9 = "NUM_NINE",
    NUMPAD0 = "NUM_ZERO",
    NUMPAD1 = "NUM_ONE",
    NUMPAD2 = "NUM_TWO",
    NUMPAD3 = "NUM_THREE",
    NUMPAD4 = "NUM_FOUR",
    NUMPAD5 = "NUM_FIVE",
    NUMPAD6 = "NUM_SIX",
    NUMPAD7 = "NUM_SEVEN",
    NUMPAD8 = "NUM_EIGHT",
    NUMPAD9 = "NUM_NINE",
    NUMPAD_0 = "NUM_ZERO",
    NUMPAD_1 = "NUM_ONE",
    NUMPAD_2 = "NUM_TWO",
    NUMPAD_3 = "NUM_THREE",
    NUMPAD_4 = "NUM_FOUR",
    NUMPAD_5 = "NUM_FIVE",
    NUMPAD_6 = "NUM_SIX",
    NUMPAD_7 = "NUM_SEVEN",
    NUMPAD_8 = "NUM_EIGHT",
    NUMPAD_9 = "NUM_NINE",
    MINUS = "OEM_MINUS",
    PLUS = "OEM_PLUS",
    COMMA = "OEM_COMMA",
    PERIOD = "OEM_PERIOD",
}

local KEY_DISPLAY_NAMES = {
    INS = "Insert",
    DEL = "Delete",
    HOME = "Home",
    END = "End",
    PAGE_UP = "PageUp",
    PAGE_DOWN = "PageDown",
    RETURN = "Enter",
    ESCAPE = "Esc",
    BACKSPACE = "Backspace",
    CAPS_LOCK = "CapsLock",
    NUM_LOCK = "NumLock",
    SCROLL_LOCK = "ScrollLock",
    PRINT_SCREEN = "PrintScreen",
    LEFT_ARROW = "Left",
    RIGHT_ARROW = "Right",
    UP_ARROW = "Up",
    DOWN_ARROW = "Down",
    ZERO = "0",
    ONE = "1",
    TWO = "2",
    THREE = "3",
    FOUR = "4",
    FIVE = "5",
    SIX = "6",
    SEVEN = "7",
    EIGHT = "8",
    NINE = "9",
    NUM_ZERO = "Num0",
    NUM_ONE = "Num1",
    NUM_TWO = "Num2",
    NUM_THREE = "Num3",
    NUM_FOUR = "Num4",
    NUM_FIVE = "Num5",
    NUM_SIX = "Num6",
    NUM_SEVEN = "Num7",
    NUM_EIGHT = "Num8",
    NUM_NINE = "Num9",
    OEM_MINUS = "-",
    OEM_PLUS = "+",
    OEM_COMMA = ",",
    OEM_PERIOD = ".",
}

local function TrimString(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function FormatKeyDisplay(canonical)
    if not canonical or canonical == "" then
        return "Disabled"
    end
    return KEY_DISPLAY_NAMES[canonical] or canonical
end

local function NormalizeBoolConfig(fieldName, rawVal, defaultVal, warnings)
    if rawVal == nil then
        return defaultVal
    end
    if type(rawVal) == "boolean" then
        return rawVal
    end
    if type(rawVal) == "string" then
        local s = TrimString(rawVal):lower()
        if s == "true" or s == "1" or s == "yes" or s == "on" then
            return true
        elseif s == "false" or s == "0" or s == "no" or s == "off" then
            return false
        end
    end
    table.insert(warnings, string.format("Invalid %s '%s', fallback to %s", fieldName, tostring(rawVal), tostring(defaultVal)))
    return defaultVal
end

local function NormalizeLanguageConfig(rawVal, warnings)
    if rawVal == nil then
        return DEFAULT_CONFIG.language
    end
    if type(rawVal) ~= "string" then
        table.insert(warnings, string.format("Invalid language type (%s), fallback to '%s'", type(rawVal), DEFAULT_CONFIG.language))
        return DEFAULT_CONFIG.language
    end
    local s = TrimString(rawVal):lower():gsub("_", "-")
    if s == "" or s == "auto" then
        return "auto"
    elseif s == "zh" or s:sub(1, 3) == "zh-" or s == "chinese" or s == "cn" then
        return "zh"
    elseif s == "en" or s:sub(1, 3) == "en-" or s == "english" then
        return "en"
    end
    table.insert(warnings, string.format("Unknown language '%s', fallback to '%s'", tostring(rawVal), DEFAULT_CONFIG.language))
    return DEFAULT_CONFIG.language
end

local function LookupUE4SSKey(canonical)
    local ok, code = pcall(function()
        if Key ~= nil then
            return Key[canonical]
        end
        return nil
    end)
    if ok and code ~= nil then
        return code
    end
    return nil
end

local function ResolveKeyConfig(fieldName, rawVal, defaultKeyName, allowDisable, warnings)
    local fallbackCode = LookupUE4SSKey(defaultKeyName)
    if rawVal == nil then
        return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
    end
    if allowDisable and rawVal == false then
        return "", "Disabled", nil
    end
    if type(rawVal) ~= "string" then
        table.insert(warnings, string.format("%s must be a string, fallback to '%s'", fieldName, defaultKeyName))
        return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
    end

    local cleaned = TrimString(rawVal):upper():gsub("[%s%-]+", "_")
    if cleaned == "" then
        if allowDisable then
            return "", "Disabled", nil
        end
        table.insert(warnings, string.format("%s cannot be empty, fallback to '%s'", fieldName, defaultKeyName))
        return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
    end

    local canonical = KEY_ALIASES[cleaned] or cleaned
    local code = LookupUE4SSKey(canonical)
    if code ~= nil then
        return canonical, FormatKeyDisplay(canonical), code
    end

    -- 兼容类似 PAGE_UP 去下划线或直接匹配别名
    local compact = cleaned:gsub("_", "")
    local aliasFromCompact = KEY_ALIASES[compact]
    if aliasFromCompact then
        local aliasCode = LookupUE4SSKey(aliasFromCompact)
        if aliasCode ~= nil then
            return aliasFromCompact, FormatKeyDisplay(aliasFromCompact), aliasCode
        end
    end

    table.insert(warnings, string.format("Invalid %s '%s', fallback to '%s'", fieldName, tostring(rawVal), defaultKeyName))
    return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
end

local function LoadUserConfig()
    local warnings = {}
    local rawCfg = {}

    local okOpen, f = pcall(io.open, CONFIG_PATH, "rb")
    if okOpen and f then
        local okRead, content = pcall(function() return f:read("*a") end)
        f:close()
        if okRead and type(content) == "string" then
            -- 手动剥离 UTF-8 BOM (EF BB BF)，兼容 Windows 记事本保存
            if content:sub(1, 3) == "\239\187\191" then
                content = content:sub(4)
            end
            local env = {}
            local chunk, loadErr = load(content, "@config.lua", "t", env)
            if not chunk then
                table.insert(warnings, "config.lua syntax error, using defaults: " .. tostring(loadErr))
            else
                local okRun, res = pcall(chunk)
                if not okRun then
                    table.insert(warnings, "config.lua runtime error, using defaults: " .. tostring(res))
                elseif type(res) == "table" then
                    rawCfg = res
                else
                    -- 兼容直接赋值写法（例如 language = "en"）
                    rawCfg = env
                end
            end
        else
            table.insert(warnings, "Failed to read config.lua, using defaults")
        end
    else
        table.insert(warnings, "config.lua not found, using defaults")
    end

    local lang = NormalizeLanguageConfig(rawCfg.language, warnings)
    local toggleName, toggleDisplay, toggleCode = ResolveKeyConfig("toggleKey", rawCfg.toggleKey, DEFAULT_CONFIG.toggleKey, false, warnings)
    local lockName, lockDisplay, lockCode = ResolveKeyConfig("lockRadiusKey", rawCfg.lockRadiusKey, DEFAULT_CONFIG.lockRadiusKey, false, warnings)
    local dumpName, dumpDisplay, dumpCode = ResolveKeyConfig("dumpKey", rawCfg.dumpKey, DEFAULT_CONFIG.dumpKey, true, warnings)
    local consumeSoil = NormalizeBoolConfig("consumeSoil", rawCfg.consumeSoil, DEFAULT_CONFIG.consumeSoil, warnings)
    local soilKeyName, soilKeyDisplay, soilKeyCode = ResolveKeyConfig("soilToggleKey", rawCfg.soilToggleKey, DEFAULT_CONFIG.soilToggleKey, true, warnings)

    -- 检查未知配置键名（帮助老玩家升级手动补写时发现拼写或大小写错误）
    if type(rawCfg) == "table" then
        for k, _ in pairs(rawCfg) do
            if DEFAULT_CONFIG[k] == nil then
                table.insert(warnings, string.format("Unknown config key '%s' ignored (check spelling/case)", tostring(k)))
            end
        end
    end

    -- 重复绑定检测（按优先级 toggleKey -> lockRadiusKey -> soilToggleKey -> dumpKey，冲突时自动禁用后一项防双绑）
    local keyEntries = {
        { label = "toggleKey",     name = toggleName,  display = toggleDisplay,  code = toggleCode },
        { label = "lockRadiusKey", name = lockName,    display = lockDisplay,    code = lockCode },
        { label = "soilToggleKey", name = soilKeyName, display = soilKeyDisplay, code = soilKeyCode },
        { label = "dumpKey",       name = dumpName,    display = dumpDisplay,    code = dumpCode },
    }
    local seen = {}
    for _, item in ipairs(keyEntries) do
        if item.name ~= "" then
            if seen[item.name] then
                table.insert(warnings, string.format("Duplicate key '%s' bound to %s and %s (disabled %s)", item.name, seen[item.name], item.label, item.label))
                item.name = ""
                item.display = "Disabled"
                item.code = nil
            else
                seen[item.name] = item.label
            end
        end
    end

    Config.language = lang
    Config.toggleKeyName = keyEntries[1].name
    Config.toggleKeyDisplay = keyEntries[1].display
    Config.toggleKeyCode = keyEntries[1].code
    Config.lockRadiusKeyName = keyEntries[2].name
    Config.lockRadiusKeyDisplay = keyEntries[2].display
    Config.lockRadiusKeyCode = keyEntries[2].code
    Config.soilToggleKeyName = keyEntries[3].name
    Config.soilToggleKeyDisplay = keyEntries[3].display
    Config.soilToggleKeyCode = keyEntries[3].code
    Config.dumpKeyName = keyEntries[4].name
    Config.dumpKeyDisplay = keyEntries[4].display
    Config.dumpKeyCode = keyEntries[4].code
    Config.consumeSoil = consumeSoil
    Config.warnings = warnings

    State.consumeSoil = consumeSoil
end

-- ============================================================
-- 通用安全工具（热路径尽量使用具名函数 + pcall，消除高频闭包分配）
-- ============================================================
local VecWriteModeCache = {} -- 字段名 -> "inplace" 缓存，避免每帧重复回读校验

local function CallIsValid(obj)
    return obj:IsValid()
end

local function CallGetFullName(obj)
    return obj:GetFullName()
end

local function CallGetAddress(obj)
    return obj:GetAddress()
end

local function CallParamGet(p)
    return p:get()
end

local function CallParamSet(p, v)
    p:set(v)
end

local function ReadVecXYZRaw(vec)
    return vec.X, vec.Y, vec.Z
end

local function ReadFieldRaw(container, fieldName)
    return container[fieldName]
end

local function WriteVecInPlaceRaw(container, fieldName, x, y, z)
    local f = container[fieldName]
    f.X = x
    f.Y = y
    f.Z = z
end

local function WriteVecAssignRaw(container, fieldName, x, y, z)
    container[fieldName] = { X = x, Y = y, Z = z }
end

local function CallIsLocalPC(pc)
    if pc.IsLocalPlayerController then
        return pc:IsLocalPlayerController()
    end
    return false
end

local function IsValidUObject(obj)
    if obj == nil then return false end
    local ok, valid = pcall(CallIsValid, obj)
    return ok and valid == true
end

local function SafeGetFullName(obj)
    if not IsValidUObject(obj) then return "<invalid>" end
    local ok, name = pcall(CallGetFullName, obj)
    if ok and name then return tostring(name) end
    return "<unknown>"
end

local function SafeGetAddress(obj)
    if not IsValidUObject(obj) then return nil end
    local ok, addr = pcall(CallGetAddress, obj)
    if ok and type(addr) == "number" and addr ~= 0 then
        return addr
    end
    return nil
end

-- 标量读取向量（0 表分配、0 闭包）
local function SafeReadVecXYZ(vec)
    if vec == nil then return nil, nil, nil end
    local ok, x, y, z = pcall(ReadVecXYZRaw, vec)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return x, y, z
    end
    return nil, nil, nil
end

local function SafeReadVec(vec)
    local x, y, z = SafeReadVecXYZ(vec)
    if x ~= nil then
        return { X = x, Y = y, Z = z }
    end
    return nil
end

local function FormatVec(v)
    if not v then return "nil" end
    return string.format("(%.2f, %.2f, %.2f)", v.X, v.Y, v.Z)
end

local function VecSub(a, b)
    return { X = a.X - b.X, Y = a.Y - b.Y, Z = a.Z - b.Z }
end

local function VecAdd(a, b)
    return { X = a.X + b.X, Y = a.Y + b.Y, Z = a.Z + b.Z }
end

local function VecScale(a, s)
    return { X = a.X * s, Y = a.Y * s, Z = a.Z * s }
end

local function VecLen(a)
    return math.sqrt(a.X * a.X + a.Y * a.Y + a.Z * a.Z)
end

local function VecDist(a, b)
    local dx = a.X - b.X
    local dy = a.Y - b.Y
    local dz = a.Z - b.Z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- 安全写入 UE FVector 字段（首次回读确认后缓存 "inplace" 模式，避免热路径每帧回读分配）
local function SafeWriteVecField(container, fieldName, targetVec)
    local tx, ty, tz = targetVec.X, targetVec.Y, targetVec.Z

    if VecWriteModeCache[fieldName] == "inplace" then
        if pcall(WriteVecInPlaceRaw, container, fieldName, tx, ty, tz) then
            return true, "inplace"
        end
        VecWriteModeCache[fieldName] = nil
    end

    local okInPlace = pcall(WriteVecInPlaceRaw, container, fieldName, tx, ty, tz)
    if okInPlace then
        local okR, f = pcall(ReadFieldRaw, container, fieldName)
        if okR and f ~= nil then
            local cx, cy, cz = SafeReadVecXYZ(f)
            if cx ~= nil then
                local dx, dy, dz = cx - tx, cy - ty, cz - tz
                if (dx * dx + dy * dy + dz * dz) < 0.0025 then
                    VecWriteModeCache[fieldName] = "inplace"
                    return true, "inplace"
                end
            end
        end
    end

    -- 备用方案：整表赋值写回
    local okAssign = pcall(WriteVecAssignRaw, container, fieldName, tx, ty, tz)
    if okAssign then
        local okR, f = pcall(ReadFieldRaw, container, fieldName)
        if okR and f ~= nil then
            local cx, cy, cz = SafeReadVecXYZ(f)
            if cx ~= nil then
                local dx, dy, dz = cx - tx, cy - ty, cz - tz
                if (dx * dx + dy * dy + dz * dz) < 0.0025 then
                    return true, "assign"
                end
            end
        end
    end

    return false, "failed"
end

local function SafeToNumber(val)
    if type(val) == "number" then return val end
    if val == nil then return nil end
    local ok, n = pcall(tonumber, val)
    if ok and type(n) == "number" then return n end
    if type(val) == "userdata" then
        local okGet, inner = pcall(CallParamGet, val)
        if okGet and type(inner) == "number" then return inner end
    end
    return nil
end

-- 兼容 UE4SS RemoteUnrealParam 解包
local function UnwrapParam(p)
    if p == nil then return nil end
    if type(p) ~= "userdata" then return p end
    local ok, val = pcall(CallParamGet, p)
    if ok and val ~= nil then
        return val
    end
    return p
end

-- 仅判断当前客户端本地玩家控制器，防止联机误改队友地形操作
local function IsLocalController(pc)
    if not IsValidUObject(pc) then return false end
    local ok, isLocal = pcall(CallIsLocalPC, pc)
    if ok then
        return isLocal == true
    end
    -- 若缺少 IsLocalPlayerController 反射，保守比对顶部缓存的 UEHelpers
    if UEHelpers and UEHelpers.GetPlayerController then
        local okPc, localPc = pcall(UEHelpers.GetPlayerController)
        if okPc and IsValidUObject(localPc) then
            return SafeGetFullName(pc) == SafeGetFullName(localPc)
        end
    end
    return false
end

-- ============================================================
-- 获取本地玩家、地形工具与当前星球球心
-- ============================================================
local function GetLocalPlayerController()
    if IsValidUObject(State.cachedPC) and IsLocalController(State.cachedPC) then
        return State.cachedPC
    end
    State.cachedPC = nil

    if UEHelpers and UEHelpers.GetPlayerController then
        local ok, pc = pcall(UEHelpers.GetPlayerController)
        if ok and IsValidUObject(pc) then
            State.cachedPC = pc
            return pc
        end
    end
    local okFind, controllers = pcall(FindAllOf, "AstroPlayerController")
    if okFind and controllers then
        for _, pc in ipairs(controllers) do
            if IsLocalController(pc) then
                State.cachedPC = pc
                return pc
            end
        end
    end
    return nil
end

local function GetLocalPawn(pc)
    pc = pc or GetLocalPlayerController()
    if IsValidUObject(pc) then
        local ok, pawn = pcall(function() return pc.Pawn end)
        if ok and IsValidUObject(pawn) then
            return pawn
        end
        local okAck, ackPawn = pcall(function() return pc.AcknowledgedPawn end)
        if okAck and IsValidUObject(ackPawn) then
            return ackPawn
        end
    end
    return nil
end

local function GetLocalDeformTool(pc)
    local pawn = GetLocalPawn(pc)
    if IsValidUObject(pawn) then
        local okTool, tool = pcall(function()
            if pawn.GetDeformTool then
                return pawn:GetDeformTool()
            end
            return pawn.CachedDeformTool
        end)
        if okTool and IsValidUObject(tool) then
            return tool
        end
    end
    -- 兜底扫描时必须校验归属当前本地玩家，绝不误拿联机队友的 DeformTool
    local pcName = IsValidUObject(pc) and SafeGetFullName(pc) or nil
    local pawnName = IsValidUObject(pawn) and SafeGetFullName(pawn) or nil
    local okFind, tools = pcall(FindAllOf, "DeformTool")
    if okFind and tools then
        for _, t in ipairs(tools) do
            if IsValidUObject(t) then
                local name = SafeGetFullName(t)
                if not name:find("Default__") then
                    local matched = false
                    pcall(function()
                        if pcName and IsValidUObject(t.OwningController) and SafeGetFullName(t.OwningController) == pcName then
                            matched = true
                        elseif pawnName and IsValidUObject(t.OwningCharacter) and SafeGetFullName(t.OwningCharacter) == pawnName then
                            matched = true
                        end
                    end)
                    if matched then
                        return t
                    end
                end
            end
        end
    end
    return nil
end

local function GetActorLocationVec(actor)
    if not IsValidUObject(actor) then return nil end
    local ok, loc = pcall(function() return actor:K2_GetActorLocation() end)
    if ok and loc then
        return SafeReadVec(loc)
    end
    return nil
end

-- 安全读取星球球心坐标（优先 ASolarBody:GetCenter()，回退 K2_GetActorLocation()）
local function GetSolarBodyCenterVec(body)
    if not IsValidUObject(body) then return nil end
    local okC, c = pcall(function()
        if body.GetCenter then
            return SafeReadVec(body:GetCenter())
        end
        return nil
    end)
    if okC and c then
        return c
    end
    return GetActorLocationVec(body)
end

-- 处理跨星球 / 切场景后的状态自动安全重置
local function HandlePlanetChange(newPlanetName, newCenter)
    if newPlanetName == nil then return end
    if State.lastPlanetName ~= nil and State.lastPlanetName ~= newPlanetName then
        Log(string.format("检测到切换星球: %s -> %s，已重置临时笔划状态",
            tostring(State.lastPlanetName), tostring(newPlanetName)),
            "Planet changed -> reset stroke state")
        State.strokeRadius = nil
        State.lastAimLocation = nil
        State.lastIdleSampleClock = -10
        State.lastClientSubmitClock = 0
        State.lastActiveDeformClock = 0
        State.brushMaterialStale = true
        State.staleBrushMaterialValue = nil
        if State.radiusLocked then
            State.radiusLocked = false
            State.lockedRadius = nil
            Log("跨星球安全保护: 已自动解除旧星球基准海拔锁定",
                "Planet changed -> auto unlocked altitude")
            if ShowLocalizedToast then
                ShowLocalizedToast("planet_unlock", ASTRO_COLOR.GoldenYellow, ASTRO_SOUND.Unlock)
            end
        end
    end
    State.lastPlanetCenter = newCenter
    State.lastPlanetName = newPlanetName
end

local function ReadLocalSolarBodyRaw(pawn)
    local b = pawn.LocalSolarBody
    if not IsValidUObject(b) and pawn.GetLocalSolarBody then
        b = pawn:GetLocalSolarBody()
    end
    return b
end

-- 获取当前所在星球球心 C（厘米）
local function GetPlanetCenter(refPos, pc)
    local now = os.clock()
    -- 优先级 1：从本地角色 LocalSolarBody 读取（按 UObject 地址缓存，避免每帧 GetFullName 拼接）
    local pawn = GetLocalPawn(pc)
    if IsValidUObject(pawn) then
        local okBody, body = pcall(ReadLocalSolarBodyRaw, pawn)
        if okBody and IsValidUObject(body) then
            local addr = SafeGetAddress(body)
            if addr ~= nil and addr == State.lastPlanetAddr and State.lastPlanetCenter ~= nil and (now - State.lastPlanetRefreshClock) < 0.5 then
                return State.lastPlanetCenter, State.lastPlanetName
            end
            local c = GetSolarBodyCenterVec(body)
            if c then
                State.lastPlanetRefreshClock = now
                if addr == nil or addr ~= State.lastPlanetAddr or State.lastPlanetName == nil then
                    local bName = SafeGetFullName(body)
                    HandlePlanetChange(bName, c)
                    State.lastPlanetAddr = addr
                    return c, bName
                end
                State.lastPlanetCenter = c
                return c, State.lastPlanetName
            end
        end
    end

    -- 优先级 2：遍历 AstroPlanet / SolarBody 挑选距离参考点最近的球体（加 0.5s 冷却限频避免每帧全表扫描）
    if (now - State.lastPlanetScanClock) < 0.5 then
        return State.lastPlanetCenter, State.lastPlanetName
    end
    State.lastPlanetScanClock = now

    local bestCenter, bestDist, bestName, bestAddr = nil, math.huge, nil, nil
    for _, clsName in ipairs({ "AstroPlanet", "SolarBody" }) do
        local okList, list = pcall(FindAllOf, clsName)
        if okList and list then
            for _, body in ipairs(list) do
                if IsValidUObject(body) then
                    local fullName = SafeGetFullName(body)
                    if not fullName:find("Default__") then
                        local c = GetSolarBodyCenterVec(body)
                        if c then
                            if refPos then
                                local d = VecDist(refPos, c)
                                if d < bestDist then
                                    bestDist = d
                                    bestCenter = c
                                    bestName = fullName
                                    bestAddr = SafeGetAddress(body)
                                end
                            else
                                bestCenter = c
                                bestName = fullName
                                bestAddr = SafeGetAddress(body)
                                break
                            end
                        end
                    end
                end
            end
        end
        if bestCenter then break end
    end

    if bestCenter then
        HandlePlanetChange(bestName, bestCenter)
        State.lastPlanetAddr = bestAddr
        State.lastPlanetRefreshClock = now
        return bestCenter, bestName
    end

    return State.lastPlanetCenter, State.lastPlanetName
end

-- 同步当前所在星球状态（供热键回调与热重载初始化提前触发跨星自动解锁）
local function SyncCurrentPlanetState(pc)
    local pawn = GetLocalPawn(pc)
    if IsValidUObject(pawn) then
        local pLoc = GetActorLocationVec(pawn)
        GetPlanetCenter(pLoc, pc)
    end
end

local function IsDeformToolActiveSafe(tool)
    if not IsValidUObject(tool) then return false end
    local okFn, active = pcall(function()
        if tool.GetIsActive then
            return tool:GetIsActive()
        end
        return nil
    end)
    if okFn and type(active) == "boolean" then
        return active
    end
    local okProp, propVal = pcall(ReadFieldRaw, tool, "ToolActive")
    if okProp and type(propVal) == "boolean" then
        return propVal
    end
    return false
end

local MAX_AIM_DIST_CM = 10000.0

-- 采样用于 Home 锁高的当前目标位置（优先 toolHit 实时缓存，其次已激活地形枪 HitLocation / GetDeformLocation，最后回退玩家位置）
local function SampleAimLocation(pc)
    local now = os.clock()
    local pawn = GetLocalPawn(pc)
    local pawnLoc = GetActorLocationVec(pawn)

    -- 1. 若最近 1.5 秒内 HandleTerrainTool Hook 捕获过 toolHit 瞄准点且距离角色合理（防跨星/传送过期缓存）
    if State.lastAimLocation and (now - State.lastAimClock) < 1.5 then
        if (not pawnLoc) or VecDist(State.lastAimLocation, pawnLoc) <= MAX_AIM_DIST_CM then
            return State.lastAimLocation, "hook_cache"
        end
    end

    -- 2. 仅当本地 DeformTool 处于展开激活状态时才读取 HitLocation / GetDeformLocation，避免收枪跨星后读到旧星球坐标
    local tool = GetLocalDeformTool(pc)
    if IsValidUObject(tool) and IsDeformToolActiveSafe(tool) then
        local okHit, hv = pcall(function() return SafeReadVec(tool.HitLocation) end)
        if okHit and hv and VecLen(hv) > 1.0 and ((not pawnLoc) or VecDist(hv, pawnLoc) <= MAX_AIM_DIST_CM) then
            return hv, "DeformTool.HitLocation"
        end
        local okFn, fv = pcall(function() return SafeReadVec(tool:GetDeformLocation()) end)
        if okFn and fv and VecLen(fv) > 1.0 and ((not pawnLoc) or VecDist(fv, pawnLoc) <= MAX_AIM_DIST_CM) then
            return fv, "DeformTool:GetDeformLocation"
        end
    end

    -- 3. 回退使用本地角色坐标
    if pawnLoc then
        return pawnLoc, "Pawn:K2_GetActorLocation"
    end

    return nil, "none"
end

-- ============================================================
-- PageUp 反射诊断导出
-- ============================================================
local function DumpClassReflection(lines, classPath, sampleObj)
    table.insert(lines, "------------------------------------------------------------")
    table.insert(lines, "Class: " .. classPath)
    local cls = nil
    local okFind, found = pcall(StaticFindObject, classPath)
    if okFind and IsValidUObject(found) then
        cls = found
    elseif IsValidUObject(sampleObj) then
        local okCls, objCls = pcall(function() return sampleObj:GetClass() end)
        if okCls and IsValidUObject(objCls) then
            cls = objCls
        end
    end

    if not IsValidUObject(cls) then
        table.insert(lines, "  <未找到 UClass>")
        return
    end

    table.insert(lines, "  FullName: " .. SafeGetFullName(cls))
    if IsValidUObject(sampleObj) then
        table.insert(lines, "  SampleObj: " .. SafeGetFullName(sampleObj))
    end

    table.insert(lines, "  [Properties]")
    local okProps, errProps = pcall(function()
        cls:ForEachProperty(function(prop)
            local pName = prop:GetFName():ToString()
            local pType = prop:GetClass():GetFName():ToString()
            local extra = ""
            if IsValidUObject(sampleObj) and (
                pName:find("Deform") or pName:find("Normal") or pName:find("Location") or
                pName:find("Operation") or pName:find("SolarBody") or pName:find("Brush") or
                pName:find("Alignment") or pName:find("Flatten")
            ) then
                local okV, v = pcall(function() return sampleObj[pName] end)
                if okV and v ~= nil then
                    local vec = SafeReadVec(v)
                    if vec then
                        extra = " = " .. FormatVec(vec)
                    else
                        extra = " = " .. tostring(v)
                    end
                end
            end
            table.insert(lines, string.format("    %s (%s)%s", pName, pType, extra))
        end)
    end)
    if not okProps then
        table.insert(lines, "    <ForEachProperty 失败: " .. tostring(errProps) .. ">")
    end

    table.insert(lines, "  [Functions]")
    local okFuncs, errFuncs = pcall(function()
        cls:ForEachFunction(function(fn)
            local fnName = fn:GetFName():ToString()
            local params = {}
            pcall(function()
                fn:ForEachProperty(function(p)
                    local pn = p:GetFName():ToString()
                    local pt = p:GetClass():GetFName():ToString()
                    table.insert(params, pn .. ":" .. pt)
                end)
            end)
            table.insert(lines, string.format("    %s(%s)", fnName, table.concat(params, ", ")))
        end)
    end)
    if not okFuncs then
        table.insert(lines, "    <ForEachFunction 失败: " .. tostring(errFuncs) .. ">")
    end
end

local function RunReflectionDump()
    local lines = {}
    table.insert(lines, "============================================================")
    table.insert(lines, string.format("SphericalFlatten 反射诊断导出 @ %s", os.date("%Y-%m-%d %H:%M:%S")))
    table.insert(lines, string.format("状态: enabled=%s radiusLocked=%s lockedRadius=%s strokeRadius=%s",
        tostring(State.enabled), tostring(State.radiusLocked),
        tostring(State.lockedRadius), tostring(State.strokeRadius)))

    local pc = GetLocalPlayerController()
    local pawn = GetLocalPawn(pc)
    local tool = GetLocalDeformTool(pc)
    local center, planetName = GetPlanetCenter(GetActorLocationVec(pawn), pc)
    table.insert(lines, string.format("星球: %s | 球心: %s", tostring(planetName), FormatVec(center)))

    DumpClassReflection(lines, "/Script/Astro.DeformTool", tool)
    DumpClassReflection(lines, "/Script/Astro.AstroPlayerController", pc)
    DumpClassReflection(lines, "/Script/Astro.AstroGameState", nil)
    DumpClassReflection(lines, "/Script/Astro.SolarBody", nil)
    DumpClassReflection(lines, "/Script/Terrain2.DeformationParamsT2", nil)

    -- 补充导出当前星球 GetVoxelVolumeComponent() 返回对象的类名与 UFunction
    pcall(function()
        local pawnLoc = GetActorLocationVec(pawn)
        if IsValidUObject(pawn) and pawn.LocalSolarBody and IsValidUObject(pawn.LocalSolarBody) then
            local body = pawn.LocalSolarBody
            if body.GetVoxelVolumeComponent and pawnLoc then
                local vvc = body:GetVoxelVolumeComponent(pawnLoc)
                if IsValidUObject(vvc) then
                    DumpClassReflection(lines, SafeGetFullName(vvc:GetClass()), vvc)
                end
            end
        end
    end)

    local okWrite, errWrite = pcall(function()
        local f = io.open(DUMP_PATH, "w")
        if f then
            f:write(table.concat(lines, "\n"), "\n")
            f:close()
        else
            error("无法打开写入: " .. DUMP_PATH)
        end
    end)

    if okWrite then
        Log("反射诊断已导出至: " .. DUMP_PATH, "Reflection dump saved: SphericalFlatten_dump.log")
    else
        Log("反射诊断导出失败: " .. tostring(errWrite), "Reflection dump FAILED: " .. tostring(errWrite))
    end
end

-- ============================================================
-- Hook 注册辅助
-- ============================================================
local function TryRegisterHook(key, funcPath, callback)
    if State.hooksRegistered[key] then
        return true
    end
    local ok, err = pcall(function()
        RegisterHook(funcPath, callback)
    end)
    if ok then
        State.hooksRegistered[key] = true
        Log("Hook 注册成功: " .. funcPath, "Hook OK: " .. funcPath)
        return true
    else
        Log("Hook 注册失败 (稍后可重试): " .. funcPath .. " | " .. tostring(err),
            "Hook FAIL: " .. funcPath)
        return false
    end
end

-- ============================================================
-- 主动构造 FDeformationParamsT2 并调用 AstroGameState:DoDeformation
-- ============================================================
local function InspectDeformationParamsStruct(force)
    if State.deformStructInspected and not force then
        return State.deformStructFields, State.deformStructFieldCount
    end
    State.deformStructInspected = true
    local fields = {}
    local list = {}

    local function CollectFromStruct(structObj, label)
        if not IsValidUObject(structObj) then return false end
        local okEach = pcall(function()
            structObj:ForEachProperty(function(prop)
                local pName = prop:GetFName():ToString()
                local pType = prop:GetClass():GetFName():ToString()
                if not fields[pName] then
                    fields[pName] = pType
                    table.insert(list, pName .. ":" .. pType)
                end
            end)
        end)
        if okEach and #list > 0 then
            Log(string.format("已解析 DeformationParamsT2 结构 (%s, %d 字段): %s",
                label, #list, table.concat(list, ", ")),
                string.format("Inspected DeformationParamsT2 (%d fields)", #list))
            return true
        end
        return false
    end

    -- 优先级 1：直接查找 /Script/Terrain2.DeformationParamsT2
    local okFind, st = pcall(StaticFindObject, "/Script/Terrain2.DeformationParamsT2")
    if okFind and CollectFromStruct(st, "/Script/Terrain2.DeformationParamsT2") then
        State.deformStructFields = fields
        State.deformStructFieldCount = #list
        return fields, #list
    end

    -- 优先级 2：从 /Script/Astro.AstroGameState:DoDeformation 第一个 StructProperty 参数反查 GetStruct()
    local okFn, fn = pcall(StaticFindObject, "/Script/Astro.AstroGameState:DoDeformation")
    if okFn and IsValidUObject(fn) then
        pcall(function()
            fn:ForEachProperty(function(prop)
                local pt = prop:GetClass():GetFName():ToString()
                if pt == "StructProperty" and prop.GetStruct then
                    local innerSt = prop:GetStruct()
                    CollectFromStruct(innerSt, "DoDeformation.params->GetStruct()")
                end
            end)
        end)
    end

    State.deformStructFields = fields
    State.deformStructFieldCount = #list
    if #list == 0 then
        Log("警告: 未能通过反射枚举 DeformationParamsT2 字段，将使用安全默认字段集",
            "WARN: DeformationParamsT2 fields unavailable; using defaults")
    end
    return fields, #list
end

-- 观测到有效 GameState 时对比名称/失效标记，替代全局 NotifyOnNewObject 检测切换存档
local function NotifyGameStateObserved(gs)
    local gsName = SafeGetFullName(gs)
    if gsName == "<invalid>" or gsName == "<unknown>" then return end
    local changed = State.gameStateWasInvalidated or (State.lastGameStateName ~= nil and State.lastGameStateName ~= gsName)
    State.gameStateWasInvalidated = false
    State.lastGameStateName = gsName
    if changed then
        State.enabled = false
        State.radiusLocked = false
        State.lockedRadius = nil
        State.strokeRadius = nil
        State.lastPlanetCenter = nil
        State.lastPlanetName = nil
        State.lastPlanetAddr = nil
        State.lastPlanetRefreshClock = -10
        State.lastAimLocation = nil
        State.lastIdleSampleClock = -10
        State.lastClientSubmitClock = 0
        State.lastActiveDeformClock = 0
        State.inSelfDeformCall = false
        State.clientOverrideRpcPawn = nil
        State.lastRpcInstOverrideOk = nil
        State.brushMaterialStale = true
        State.staleBrushMaterialValue = nil
        State.cachedPC = nil
        State.toastStatics = nil
        State.toastDefaultIcon = nil
        State.toastDbProbed = false
        State.i18nLib = nil
        State.lastDetectedLang = nil
        State.activeDeformLogCount = 0
        State.toastLogCount = 0
        VecWriteModeCache = {}
        Log("检测到新 GameState，已重置总开关、星球缓存与海拔锁定状态",
            "New GameState -> reset toggle, planet & altitude lock")
    end
end

-- O(1) 缓存直读优先，仅在缓存缺失或失效时回退 World.GameState 与 FindAllOf
local function GetAstroGameState(pc)
    if State.cachedGameState ~= nil then
        if IsValidUObject(State.cachedGameState) then
            return State.cachedGameState
        end
        State.gameStateWasInvalidated = true
        State.cachedGameState = nil
    end

    local found = nil

    -- 优先级 1：从传入控制器（或缓存控制器）的 GetWorld().GameState 读取（O(1)）
    local refPc = IsValidUObject(pc) and pc or (IsValidUObject(State.cachedPC) and State.cachedPC or nil)
    if refPc then
        local okW, w = pcall(function() return refPc:GetWorld() end)
        if okW and IsValidUObject(w) then
            local okGS, gs = pcall(function() return w.GameState end)
            if okGS and IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                found = gs
            end
        end
    end

    -- 优先级 2：从顶部缓存的 UEHelpers.GetWorld().GameState 读取（O(1)）
    if not found and UEHelpers and UEHelpers.GetWorld then
        local okW, w = pcall(UEHelpers.GetWorld)
        if okW and IsValidUObject(w) then
            local okGS, gs = pcall(function() return w.GameState end)
            if okGS and IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                found = gs
            end
        end
    end

    -- 优先级 3（最后兜底）：全表查找非默认实例
    if not found then
        local okList, list = pcall(FindAllOf, "AstroGameState")
        if okList and list then
            for _, gs in ipairs(list) do
                if IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                    found = gs
                    break
                end
            end
        end
    end

    if found then
        State.cachedGameState = found
        NotifyGameStateObserved(found)
        return found
    end
    return nil
end

-- 根据泥土消耗开关解析 DeformationParamsT2.Instigator（反射确认其为 WeakObjectProperty，实测传 tool 可正常结算土壤与采矿）
local function ResolveDeformInstigator(tool, pawn, useToolInstigator)
    if not useToolInstigator then
        if IsValidUObject(pawn) then
            return pawn, "pawn"
        end
        return nil, "none"
    end

    if IsValidUObject(tool) then
        return tool, "tool"
    end
    if IsValidUObject(pawn) then
        return pawn, "pawn_fallback"
    end
    return nil, "none"
end

-- 安全检测当前存档是否处于创造模式
local function IsCreativeModeActiveSafe(gs)
    if not IsValidUObject(gs) then
        return false
    end
    local okFn, valFn = pcall(function()
        if gs.IsCreativeModeActive then
            return gs:IsCreativeModeActive()
        end
        return nil
    end)
    if okFn and type(valFn) == "boolean" then
        return valFn
    end
    local okProp, valProp = pcall(ReadFieldRaw, gs, "bCreativeModeActive")
    if okProp and type(valProp) == "boolean" then
        return valProp
    end
    return false
end

-- 创造模式下同步游戏原版「变形时不收集资源」设置
local function IsCreativeNoResourceCollection(controller)
    if not IsValidUObject(controller) then
        return false
    end
    local okFn, val = pcall(function()
        if controller.IsCreativeCollectResourcesWhileDeformingDisabled then
            return controller:IsCreativeCollectResourcesWhileDeformingDisabled()
        end
        return false
    end)
    return okFn and val == true
end

-- 具名属性读取辅助（消除热路径闭包分配）
local function CallDetermineSedimentTankAmount(tool)
    if tool.DetermineSedimentTankAmount then
        tool:DetermineSedimentTankAmount()
    end
end

local function CallHasTankReserves(tool)
    if tool.HasTankReservesNecessaryToAdditivelyDeform then
        return tool:HasTankReservesNecessaryToAdditivelyDeform()
    end
    return nil
end

local function CallGetSedimentAvailable(tool)
    if tool.GetSedimentAvailable then
        return tool:GetSedimentAvailable()
    end
    return nil
end

local function ReadBrushScaleRaw(tool)
    if tool.GetEffectiveBrushScale then
        return tool:GetEffectiveBrushScale()
    end
    return tool.BaseBrushDeformationScale
end

local function ReadDeformIntensityRaw(tool)
    if tool.GetEffectiveDeformationIntensity then
        return tool:GetEffectiveDeformationIntensity()
    end
    return tool.BaseDeformationItensity
end

local function ReadHardnessTierRaw(tool)
    if tool.AuthorityGetEffectiveHardnessTier then
        return tool:AuthorityGetEffectiveHardnessTier()
    end
    return nil
end

local function ReadBrushMaterialRaw(tool)
    return tool.BrushMaterialIndex
end

-- 生存模式下刷新土壤罐缓存并判断是否有足够土壤用于填洼整平
local function HasSoilForAdditiveFlatten(tool, needAmountForLog)
    if not IsValidUObject(tool) then
        return false, nil
    end

    -- 拦截 HandleTerrainTool 后原版可能未自动刷新储备状态，先主动刷新一次
    pcall(CallDetermineSedimentTankAmount, tool)

    local okRes, hasRes = pcall(CallHasTankReserves, tool)
    local isResBool = (okRes and type(hasRes) == "boolean")

    -- 若储备状态明确充足且无需记录调试日志，跳过每帧 GetSedimentAvailable 反射
    if isResBool and hasRes == true and not needAmountForLog then
        return true, nil
    end

    local sedAvail = nil
    local okSed, sedVal = pcall(CallGetSedimentAvailable, tool)
    if okSed then
        sedAvail = SafeToNumber(sedVal)
    end
    if sedAvail == nil then
        local okProp, propVal = pcall(ReadFieldRaw, tool, "TotalSedimentAvailable")
        if okProp then
            sedAvail = SafeToNumber(propVal)
        end
    end

    if isResBool then
        -- 空罐恢复滞回兜底：若原版因 isUsing=false 暂未翻转储备标志但实测罐内余量 > 5%，放行填土整平
        if hasRes == false and type(sedAvail) == "number" and sedAvail > 0.05 then
            return true, sedAvail
        end
        return hasRes, sedAvail
    end

    if type(sedAvail) == "number" then
        return (sedAvail > 0.0001), sedAvail
    end
    -- 反射意外缺失时保守放行，避免整平完全失效
    return true, nil
end

-- 预分配复用表，消除热路径每帧构建嵌套表造成的 Lua GC 抖动
local ReusableLoc = { X = 0.0, Y = 0.0, Z = 0.0 }
local ReusableNorm = { X = 0.0, Y = 0.0, Z = 0.0 }
local ReusableDeformParams = {}

local function BuildDeformParamsTable(fieldsMap, fieldCount, tool, pawn, newPos, newNormal, effectiveOp, dt, useToolInstigator, noResourceCollection)
    local useAllDefaults = (fieldCount == 0)

    local scale = 350.0
    local okS, s = pcall(ReadBrushScaleRaw, tool)
    if okS and type(s) == "number" and s > 10.0 then scale = s end

    local intensity = 0.5
    local okI, it = pcall(ReadDeformIntensityRaw, tool)
    if okI and type(it) == "number" and it > 0.0 then intensity = it end

    local hardness = 0
    local okH, h = pcall(ReadHardnessTierRaw, tool)
    if okH and type(h) == "number" then hardness = math.floor(h) end

    -- 实测原版默认中性灰土材质索引为 128（HardnessLevel=0）；FlattenSubtractOnly(7)（含空罐降级）对齐原版传 -1；
    -- 其余填土整平优先复用地形枪当前有效材质索引（兼容地形分析仪/选色），跨星球/切档残留期与无效值回退 128
    local materialIndex = 128
    if effectiveOp == 7 then
        materialIndex = -1
    else
        local okM, rawMat = pcall(ReadBrushMaterialRaw, tool)
        local m = okM and SafeToNumber(rawMat) or nil
        if State.brushMaterialStale then
            if m == nil or m < 0 or m > 32767 then
                State.brushMaterialStale = false
                State.staleBrushMaterialValue = nil
            else
                local mi = math.floor(m)
                if mi == 128 then
                    State.brushMaterialStale = false
                    State.staleBrushMaterialValue = nil
                elseif State.staleBrushMaterialValue == nil then
                    State.staleBrushMaterialValue = mi
                elseif mi ~= State.staleBrushMaterialValue then
                    -- 检测到材质索引相较旧星残留值发生变化（如创造模式新选色），立即解除残留保护
                    State.brushMaterialStale = false
                    State.staleBrushMaterialValue = nil
                    materialIndex = mi
                end
            end
        elseif m ~= nil and m >= 0 and m <= 32767 then
            materialIndex = math.floor(m)
        end
    end

    local instObj, instTag = ResolveDeformInstigator(tool, pawn, useToolInstigator)

    State.deformSeq = State.deformSeq + 1
    ReusableLoc.X = newPos.X
    ReusableLoc.Y = newPos.Y
    ReusableLoc.Z = newPos.Z
    ReusableNorm.X = newNormal.X
    ReusableNorm.Y = newNormal.Y
    ReusableNorm.Z = newNormal.Z

    local t = ReusableDeformParams
    if (useAllDefaults or fieldsMap.Instigator ~= nil) and IsValidUObject(instObj) then
        t.Instigator = instObj
    else
        t.Instigator = nil
    end
    if useAllDefaults or fieldsMap.Location ~= nil then t.Location = ReusableLoc end
    if useAllDefaults or fieldsMap.Center ~= nil then t.Center = ReusableLoc end
    if useAllDefaults or fieldsMap.Normal ~= nil then t.Normal = ReusableNorm end
    if useAllDefaults or fieldsMap.DeformationNormal ~= nil then t.DeformationNormal = ReusableNorm end
    if useAllDefaults or fieldsMap.Operation ~= nil then t.Operation = effectiveOp end
    if useAllDefaults or fieldsMap.Shape ~= nil then t.Shape = 0 end
    if useAllDefaults or fieldsMap.Scale ~= nil then t.Scale = scale end
    if useAllDefaults or fieldsMap.Intensity ~= nil then t.Intensity = intensity end
    if useAllDefaults or fieldsMap.DeltaTime ~= nil then t.DeltaTime = dt end
    if useAllDefaults or fieldsMap.HardnessPenetration ~= nil then t.HardnessPenetration = hardness end
    if useAllDefaults or fieldsMap.SequenceNumber ~= nil then t.SequenceNumber = (State.deformSeq % 65535) + 1 end
    if useAllDefaults or fieldsMap.MaterialIndex ~= nil then t.MaterialIndex = materialIndex end
    if useAllDefaults or fieldsMap.ForceRemoveDecorators ~= nil then t.ForceRemoveDecorators = false end
    if useAllDefaults or fieldsMap.CreativeModeNoResourceCollection ~= nil then t.CreativeModeNoResourceCollection = (noResourceCollection == true) end
    if useAllDefaults or fieldsMap.bUseAlternatePolygonization ~= nil then t.bUseAlternatePolygonization = false end
    if useAllDefaults or fieldsMap.bEasyUnbury ~= nil then t.bEasyUnbury = false end
    if useAllDefaults or fieldsMap.bForceUnburyWithNoDeformationEvent ~= nil then t.bForceUnburyWithNoDeformationEvent = false end
    if useAllDefaults or fieldsMap.AutoCreateResourceEfficiency ~= nil then t.AutoCreateResourceEfficiency = 0.0 end

    return t, scale, intensity, hardness, instTag
end

-- ============================================================
-- v0.7.0 游戏内官方原生 Toast 通知与 UI 音效
-- 说明：优先调用 AstroNotificationStatics:PresentBiomeToastNotification（单槽即时顶替、
--       不排队、无冷却、与游戏普通 Toast 隔离），极端情况下回退 PresentToastNotification。
--       仅纯本地调用（不走网络 RPC），单机/房主/客机均可直接显示。
-- ============================================================
local function MakeFText(str)
    local textStr = tostring(str or "")
    -- 1. 优先尝试 UE4SS 全局 FText(string) 构造器
    if type(FText) == "function" then
        local okFt, ft = pcall(FText, textStr)
        if okFt and ft ~= nil then
            return ft, "global_FText"
        end
    end
    -- 2. 回退尝试 KismetTextLibrary:Conv_StringToText(string)
    local okK, ftK = pcall(function()
        local lib = StaticFindObject("/Script/Engine.Default__KismetTextLibrary")
        if IsValidUObject(lib) and lib.Conv_StringToText then
            return lib:Conv_StringToText(textStr)
        end
        return nil
    end)
    if okK and ftK ~= nil then
        return ftK, "KismetTextLibrary"
    end
    -- 绝不传裸 string 冒险
    return nil, "unavailable"
end

local function IsBadToastIconName(name)
    if not name then return true end
    local lower = name:lower()
    return lower:find("oxygen") ~= nil
        or lower:find("suffocat") ~= nil
        or lower:find("nopower") ~= nil
        or lower:find("no_power") ~= nil
end

local function ProbeNotificationDatabase(statics)
    if State.toastDbProbed then return end
    State.toastDbProbed = true

    pcall(function()
        if not (IsValidUObject(statics) and statics.GetAstroNotificationDatabase) then
            return
        end
        local db = statics:GetAstroNotificationDatabase()
        if not IsValidUObject(db) then
            Log("Toast 数据库探查: GetAstroNotificationDatabase 返回无效对象",
                "ToastDB probe: invalid db object")
            return
        end

        -- 优先借用清爽的通用任务图标 MissionObjectiveProgressNotifIcon
        pcall(function()
            local icon = db.MissionObjectiveProgressNotifIcon
            if IsValidUObject(icon) then
                State.toastDefaultIcon = icon
            end
        end)

        -- 图标兜底：从名称含 Icon 且非缺氧/断电警告的 ObjectProperty 中挑选
        if State.toastDefaultIcon == nil then
            local cls = nil
            pcall(function() cls = db:GetClass() end)
            if IsValidUObject(cls) then
                pcall(function()
                    cls:ForEachProperty(function(prop)
                        if State.toastDefaultIcon ~= nil then return end
                        local pName, pType = nil, nil
                        pcall(function() pName = prop:GetFName():ToString() end)
                        pcall(function() pType = prop:GetClass():GetFName():ToString() end)
                        if pType == "ObjectProperty" and pName and pName:lower():find("icon") and not IsBadToastIconName(pName) then
                            pcall(function()
                                local obj = db[pName]
                                if IsValidUObject(obj) and not IsBadToastIconName(SafeGetFullName(obj)) then
                                    State.toastDefaultIcon = obj
                                end
                            end)
                        end
                    end)
                end)
            end
        end
    end)

    local iconName = IsValidUObject(State.toastDefaultIcon) and SafeGetFullName(State.toastDefaultIcon) or "nil"
    Log("Toast 图标探查完成: icon=" .. iconName,
        "ToastDB probed: hasIcon=" .. tostring(IsValidUObject(State.toastDefaultIcon)))
end

local function GetToastStatics()
    local statics = State.toastStatics
    if not IsValidUObject(statics) then
        local okFind, found = pcall(StaticFindObject, "/Script/Astro.Default__AstroNotificationStatics")
        if okFind and IsValidUObject(found) then
            statics = found
            State.toastStatics = found
        else
            statics = nil
        end
    end
    if not IsValidUObject(statics) or (not statics.PresentBiomeToastNotification and not statics.PresentToastNotification) then
        return nil
    end
    return statics
end

ShowNativeToast = function(title, body, badgeColor, soundEvent, pc)
    local targetPc = IsValidUObject(pc) and pc or GetLocalPlayerController()
    if not IsValidUObject(targetPc) then
        return false
    end

    local statics = GetToastStatics()
    if not statics then
        Log("Toast 发送跳过: 未找到 Default__AstroNotificationStatics 或通知函数",
            "Toast SKIP: AstroNotificationStatics unavailable")
        return false
    end

    if State.toastDbProbed and State.toastDefaultIcon ~= nil and not IsValidUObject(State.toastDefaultIcon) then
        State.toastDefaultIcon = nil
        State.toastDbProbed = false
    end
    ProbeNotificationDatabase(statics)

    local titleText, ftModeT = MakeFText(title)
    local bodyText, ftModeB = MakeFText(body)
    if titleText == nil or bodyText == nil then
        Log(string.format("Toast 发送跳过: FText 构造失败 (title=%s body=%s)", tostring(ftModeT), tostring(ftModeB)),
            "Toast SKIP: FText unavailable")
        return false
    end

    local color = badgeColor or ASTRO_COLOR.AstroBlue
    local snd = (soundEvent ~= nil) and tostring(soundEvent) or ""
    local hasIcon = IsValidUObject(State.toastDefaultIcon)
    local authoringData = {
        CustomBadgeColor = color,
        ToastTitle = titleText,
        ToastText = bodyText,
        SoundEvent = snd,
    }
    if hasIcon then
        authoringData.ResourceObjectBadge = State.toastDefaultIcon
    end

    -- 优先使用官方单槽即时顶替接口 PresentBiomeToastNotification（0ms 替换、不排队、与普通 Toast 隔离）
    local apiName = "Toast"
    local okCall, errCall = false, nil
    if statics.PresentBiomeToastNotification then
        apiName = "BiomeToast"
        okCall, errCall = pcall(function()
            statics:PresentBiomeToastNotification(targetPc, authoringData)
        end)
    else
        okCall, errCall = pcall(function()
            statics:PresentToastNotification(targetPc, authoringData, false)
        end)
    end

    if (not okCall) or State.toastLogCount < 10 then
        if okCall then
            State.toastLogCount = State.toastLogCount + 1
        end
        Log(string.format(
            "Toast 发送 [%s] api=%s ok=%s err=%s ft=%s/%s color=%s icon=%s snd=%s",
            tostring(title), apiName, tostring(okCall), tostring(errCall),
            tostring(ftModeT), tostring(ftModeB), tostring(color),
            tostring(hasIcon), tostring(snd)
        ), string.format(
            "Toast api=%s ok=%s ft=%s color=%s icon=%s",
            apiName, tostring(okCall), tostring(ftModeT), tostring(color), tostring(hasIcon)
        ))
    end

    return okCall
end

-- ============================================================
-- v0.8.0 自动游戏语言识别与双语 Toast 文案（仅在 GameThread 调用）
-- ============================================================
local function SafeUnrealStringToLua(val)
    if val == nil then return nil end
    if type(val) == "string" then
        return val
    end
    local okToStr, s = pcall(function()
        if val.ToString then
            return val:ToString()
        end
        return nil
    end)
    if okToStr and type(s) == "string" then
        return s
    end
    local okT, ts = pcall(tostring, val)
    if okT and type(ts) == "string" and not ts:find("^userdata:") and not ts:find("^table:") then
        return ts
    end
    return nil
end

local function DetectGameLanguage()
    local detectedRaw = nil
    local source = "fallback"

    -- 优先级 1：KismetInternationalizationLibrary (GetCurrentLanguage -> GetCurrentCulture)
    local lib = State.i18nLib
    if not IsValidUObject(lib) then
        local okFind, found = pcall(StaticFindObject, "/Script/Engine.Default__KismetInternationalizationLibrary")
        if okFind and IsValidUObject(found) then
            lib = found
            State.i18nLib = found
        else
            lib = nil
        end
    end

    if IsValidUObject(lib) then
        local okLang, langVal = pcall(function()
            if lib.GetCurrentLanguage then
                return lib:GetCurrentLanguage()
            end
            return nil
        end)
        if okLang then
            local s = SafeUnrealStringToLua(langVal)
            if s and TrimString(s) ~= "" then
                detectedRaw = s
                source = "GetCurrentLanguage"
            end
        end

        if not detectedRaw then
            local okCul, culVal = pcall(function()
                if lib.GetCurrentCulture then
                    return lib:GetCurrentCulture()
                end
                return nil
            end)
            if okCul then
                local s = SafeUnrealStringToLua(culVal)
                if s and TrimString(s) ~= "" then
                    detectedRaw = s
                    source = "GetCurrentCulture"
                end
            end
        end
    end

    -- 优先级 2：兜底 KismetSystemLibrary:GetDefaultLanguage()
    if not detectedRaw then
        local okSys, sysVal = pcall(function()
            local sysLib = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            if IsValidUObject(sysLib) and sysLib.GetDefaultLanguage then
                return sysLib:GetDefaultLanguage()
            end
            return nil
        end)
        if okSys then
            local s = SafeUnrealStringToLua(sysVal)
            if s and TrimString(s) ~= "" then
                detectedRaw = s
                source = "KismetSystemLibrary.GetDefaultLanguage"
            end
        end
    end

    local resolved = "en"
    if detectedRaw then
        local lower = TrimString(detectedRaw):lower():gsub("_", "-")
        if lower:sub(1, 2) == "zh" or lower:find("chinese", 1, true) then
            resolved = "zh"
        end
    end

    if State.lastDetectedLang ~= resolved then
        State.lastDetectedLang = resolved
        Log(string.format("Auto language detected: %s (raw=%s, src=%s)",
            resolved, tostring(detectedRaw), source),
            string.format("Auto language: %s (raw=%s)", resolved, tostring(detectedRaw)))
    end

    return resolved
end

local function GetEffectiveLanguage()
    if Config.language == "zh" or Config.language == "en" then
        return Config.language
    end
    return DetectGameLanguage()
end

local TOAST_TEXT = {
    planet_unlock = {
        zh = { "跨星球自动解锁", "已切换星球，旧海拔锁定已解除" },
        en = { "Planet Changed", "Previous altitude lock cleared" },
    },
    fuse_blocked = {
        zh = { "球面整平已拦截", "海拔差超 100m（当前 %.1fm / 锁定 %.1fm），请按 %s 重锁" },
        en = { "Flatten Blocked", "Delta > 100m (cur %.1fm / lock %.1fm), press %s to relock" },
    },
    toggle_on_locked = {
        zh = { "球面整平：已开启", "已锁定海拔 R = %.2f m" },
        en = { "Spherical Flatten: ON", "Locked altitude R = %.2f m" },
    },
    toggle_on_auto = {
        zh = { "球面整平：已开启", "自动落笔海拔（按 %s 锁高）" },
        en = { "Spherical Flatten: ON", "Auto stroke altitude (%s to lock)" },
    },
    toggle_off = {
        zh = { "球面整平：已关闭", "已恢复原版整平手感" },
        en = { "Spherical Flatten: OFF", "Restored vanilla flattening" },
    },
    lock_cleared = {
        zh = { "海拔锁定：已解除", "下次整平将自动取落笔点海拔" },
        en = { "Altitude Lock: OFF", "Next stroke uses aim altitude" },
    },
    lock_fail_no_aim = {
        zh = { "海拔锁定失败", "未检测到瞄准点或角色位置，请进入存档后重试" },
        en = { "Altitude Lock Failed", "No aim or character position found" },
    },
    lock_fail_no_planet = {
        zh = { "海拔锁定失败", "未检测到当前星球球心" },
        en = { "Altitude Lock Failed", "Current planet center not found" },
    },
    lock_fail_invalid_r = {
        zh = { "海拔锁定失败", "计算海拔半径异常" },
        en = { "Altitude Lock Failed", "Invalid altitude radius" },
    },
    lock_on = {
        zh = { "海拔锁定：已锁定", "基准半径 R = %.2f m" },
        en = { "Altitude Lock: ON", "Target radius R = %.2f m" },
    },
    dump_saved = {
        zh = { "反射诊断已导出", "已保存至 SphericalFlatten_dump.log" },
        en = { "Reflection Dump Saved", "Saved to SphericalFlatten_dump.log" },
    },
    soil_on = {
        zh = { "土壤消耗：已开启", "按原版规则耗土、攒土与采矿" },
        en = { "Soil Use: ON", "Vanilla soil use & resource collection" },
    },
    soil_off = {
        zh = { "土壤消耗：已关闭", "免土壤模式（不耗土、不吸杂矿）" },
        en = { "Soil Use: OFF", "Free soil mode (no soil used or collected)" },
    },
    hot_reloaded = {
        zh = { "脚本已热重载", "球面整平已重置为关闭（按 %s 开启）" },
        en = { "Script Hot-Reloaded", "Reset to OFF (press %s to enable)" },
    },
}

ShowLocalizedToast = function(msgKey, badgeColor, soundEvent, pc, ...)
    local entry = TOAST_TEXT[msgKey]
    if not entry then return false end
    local lang = GetEffectiveLanguage()
    local pair = entry[lang] or entry.en
    local title = pair[1]
    local body = pair[2]
    if select("#", ...) > 0 then
        local okFmt, formatted = pcall(string.format, body, ...)
        if okFmt then
            body = formatted
        end
    end
    return ShowNativeToast(title, body, badgeColor, soundEvent, pc)
end

-- ============================================================
-- HandleTerrainTool 具名辅助函数（消除热路径闭包分配与死代码）
-- ============================================================
local function ReadBlockingHitRaw(toolHit)
    return toolHit.bBlockingHit
end

local function ReadToolHitImpactPointRaw(toolHit)
    return SafeReadVecXYZ(toolHit.ImpactPoint)
end

local function ReadToolHitLocationRaw(toolHit)
    return SafeReadVecXYZ(toolHit.Location)
end

local function ReadToolPrevHitLocRaw(tool)
    return SafeReadVecXYZ(tool.HitLocation)
end

local function ReadToolOperationRaw(tool)
    return tool.Operation
end

local function ReadOwningControllerRaw(tool)
    return tool.OwningController
end

local function ReadOwningCharacterRaw(tool)
    return tool.OwningCharacter
end

local function CallHasAuthorityRaw(controller, gs)
    if IsValidUObject(controller) and controller.HasAuthority then
        return controller:HasAuthority()
    elseif IsValidUObject(gs) and gs.HasAuthority then
        return gs:HasAuthority()
    end
    return true
end

local function CallGsDoDeformationRaw(gs, deformParams)
    gs:DoDeformation(deformParams, false)
end

local function CallControllerServerDeformRaw(controller, deformParams)
    controller:ServerDoDeformation(deformParams)
end

local function WriteStructInstigatorRaw(paramsStruct, obj)
    paramsStruct.Instigator = obj
end

local function ReadStructInstigatorRaw(paramsStruct)
    return paramsStruct.Instigator
end

-- 从 toolHit / tool.HitLocation 提取有效命中点；若 bBlockingHit == false（指向天空/虚空）则严禁回退旧坐标
local function ExtractHitPosition(tool, toolHit)
    if toolHit ~= nil then
        local okB, blocking = pcall(ReadBlockingHitRaw, toolHit)
        local hasBlocking = (okB and type(blocking) == "boolean")
        if hasBlocking and blocking == false then
            return nil, "miss"
        end

        local okIP, ix, iy, iz = pcall(ReadToolHitImpactPointRaw, toolHit)
        if okIP and ix ~= nil then
            if (hasBlocking and blocking == true) or ((ix * ix + iy * iy + iz * iz) > 1.0) then
                return { X = ix, Y = iy, Z = iz }, "toolHit.ImpactPoint"
            end
        end

        local okL, lx, ly, lz = pcall(ReadToolHitLocationRaw, toolHit)
        if okL and lx ~= nil then
            if (hasBlocking and blocking == true) or ((lx * lx + ly * ly + lz * lz) > 1.0) then
                return { X = lx, Y = ly, Z = lz }, "toolHit.Location"
            end
        end
        return nil, "none"
    end

    local okP, px, py, pz = pcall(ReadToolPrevHitLocRaw, tool)
    if okP and px ~= nil and (px * px + py * py + pz * pz) > 1.0 then
        return { X = px, Y = py, Z = pz }, "tool.HitLocation"
    end
    return nil, "none"
end

-- 具名回调：/Script/Astro.DeformTool:HandleTerrainTool
-- 真实签名：(Controller, toolHit, ClickResult, startedInteraction, endedInteraction, isUsingTool, justActivated, canUse)
local function OnHandleTerrainTool(Context, ControllerParam, ToolHitParam, ClickResultParam, StartedParam, EndedParam, IsUsingParam, JustActivatedParam, CanUseParam)
    local now = os.clock()

    -- 零解包快路径：关闭态下未满 0.15s 且无材质残留待清理时，直接跳过全部 RemoteUnrealParam.get()
    if not State.enabled then
        if not State.radiusLocked and State.strokeRadius ~= nil then
            State.strokeRadius = nil
            State.lastActiveDeformClock = 0
            State.lastClientSubmitClock = 0
        end
        if (not State.brushMaterialStale) and (now - State.lastIdleSampleClock) < 0.15 then
            return
        end
    end

    local tool = UnwrapParam(Context)
    if not IsValidUObject(tool) then return end

    local controller = UnwrapParam(ControllerParam)
    if IsValidUObject(controller) then
        -- 仅对当前客户端本地玩家生效，绝不干扰联机队友
        if not IsLocalController(controller) then return end
    else
        controller = GetLocalPlayerController()
    end

    -- 平时命中 O(1) 缓存仅 1 次 IsValid，切换存档后掏枪即刻重置旧锁高
    GetAstroGameState(controller)

    local started = (UnwrapParam(StartedParam) == true)
    local ended = (UnwrapParam(EndedParam) == true)
    local isUsing = (UnwrapParam(IsUsingParam) == true)
    local canUse = (UnwrapParam(CanUseParam) ~= false)

    if ended and not State.radiusLocked then
        State.strokeRadius = nil
        State.lastActiveDeformClock = 0
        State.lastClientSubmitClock = 0
    end

    local toolHit = UnwrapParam(ToolHitParam)

    -- 首次捕获 toolHit (FHitResult) 时打印可读字段以便核对
    if toolHit ~= nil and not State.dumpedToolHitOnce then
        State.dumpedToolHitOnce = true
        local fields = {}
        for _, fname in ipairs({ "Location", "ImpactPoint", "Normal", "ImpactNormal", "Distance", "bBlockingHit", "TraceStart", "TraceEnd" }) do
            local okF, fv = pcall(ReadFieldRaw, toolHit, fname)
            if okF and fv ~= nil then
                local vec = SafeReadVec(fv)
                table.insert(fields, fname .. "=" .. (vec and FormatVec(vec) or tostring(fv)))
            end
        end
        Log("首次捕获 HandleTerrainTool.toolHit 字段: " .. table.concat(fields, ", "),
            "Captured HandleTerrainTool.toolHit")
    end

    -- 默认关闭态快速短路：仅在 0.15s 间隔刷新一次瞄准点供 Home 锁高
    if not State.enabled then
        State.lastIdleSampleClock = now
        if State.brushMaterialStale and isUsing and canUse then
            State.brushMaterialStale = false
            State.staleBrushMaterialValue = nil
        end
        local pos = ExtractHitPosition(tool, toolHit)
        if pos then
            State.lastAimLocation = pos
            State.lastAimClock = now
        end
        return
    end

    -- 读取真实属性 Operation（仅整平类介入，其他操作 100% 原样放行）
    local okOp, rawOp = pcall(ReadToolOperationRaw, tool)
    local opNum = okOp and SafeToNumber(rawOp) or nil
    if opNum == nil or not FLATTEN_OPS[opNum] then
        if State.brushMaterialStale and isUsing and canUse then
            State.brushMaterialStale = false
            State.staleBrushMaterialValue = nil
        end
        if (now - State.lastAimClock) >= 0.1 then
            local pos = ExtractHitPosition(tool, toolHit)
            if pos then
                State.lastAimLocation = pos
                State.lastAimClock = now
            end
        end
        return
    end

    -- 读取当前有效命中点（过滤 bBlockingHit == false 的天空/虚空射线）
    local pos, posSource = ExtractHitPosition(tool, toolHit)
    if not pos then
        if isUsing and canUse then
            -- 指向天空/虚空时屏蔽提交，避免沿用旧地面坐标挖歪
            pcall(CallParamSet, IsUsingParam, false)
        end
        return
    end

    -- 实时刷新瞄准点缓存，供 Home 精确锁高
    State.lastAimLocation = pos
    State.lastAimClock = now

    -- 未锁高时：仅在空闲超时后重置 strokeRadius（避免单次拖动内频繁重置）
    if not State.radiusLocked and isUsing and (now - State.lastDeformClock) > STROKE_IDLE_RESET_SEC then
        State.strokeRadius = nil
        State.lastActiveDeformClock = 0
        State.lastClientSubmitClock = 0
    end
    if isUsing or started then
        State.lastDeformClock = now
    end

    -- 获取星球球心 C（优先 ASolarBody:GetCenter()，按地址缓存）
    local center = GetPlanetCenter(pos, controller)
    if not center then
        return
    end

    -- 计算单位天顶法线与等高球面投影点
    local v = VecSub(pos, center)
    local d = VecLen(v)
    if d < 1.0 then return end

    local newNormal = VecScale(v, 1.0 / d)
    local targetR = d
    if State.radiusLocked and State.lockedRadius and State.lockedRadius > 1.0 then
        targetR = State.lockedRadius
    elseif isUsing or started then
        if State.strokeRadius == nil then
            State.strokeRadius = d
            Log(string.format("HandleTerrainTool 新笔划自动基准半径 R = %.2f (cm) [op=%d src=%s]",
                d, opNum, posSource),
                string.format("New stroke R = %.2f", d))
        end
        targetR = State.strokeRadius
    end
    local newPos = VecAdd(center, VecScale(newNormal, targetR))

    -- 1) 改写 DeformTool 顶层真实属性 HitLocation / HitNormal 与 toolHit，保持准星圆环贴合球面预览
    local okToolL, modeToolL = SafeWriteVecField(tool, "HitLocation", newPos)
    local okToolN, modeToolN = SafeWriteVecField(tool, "HitNormal", newNormal)
    local okHitIP, modeHitIP = false, "skip"
    local okHitIN, modeHitIN = false, "skip"
    if toolHit ~= nil then
        SafeWriteVecField(toolHit, "Location", newPos)
        okHitIP, modeHitIP = SafeWriteVecField(toolHit, "ImpactPoint", newPos)
        SafeWriteVecField(toolHit, "Normal", newNormal)
        okHitIN, modeHitIN = SafeWriteVecField(toolHit, "ImpactNormal", newNormal)
    end

    -- 2) v0.6.0 核心：屏蔽原版 C++ 歪斜整平提交，房主直调权威入口，客机执行「本地预测 + 30Hz 节流同步 RPC」
    if isUsing and canUse then
        -- 100 米物理差值熔断保护：防止误带旧星球/旧位置高度拉爆地形
        if math.abs(d - targetR) > MAX_ALTITUDE_DELTA_CM then
            if (now - State.lastFuseWarnClock) > 2.0 then
                State.lastFuseWarnClock = now
                Log(string.format(
                    "安全熔断: 当前半径 d=%.2fm 与目标 R=%.2fm 相差超过 100m，已拦截本次整平（请按 %s 重新锁高）",
                    d / 100.0, targetR / 100.0, Config.lockRadiusKeyDisplay
                ), "FUSE: delta > 100m, skipped")
                if ShowLocalizedToast then
                    ShowLocalizedToast(
                        "fuse_blocked",
                        ASTRO_COLOR.SafetyOrange,
                        ASTRO_SOUND.Alert,
                        controller,
                        d / 100.0,
                        targetR / 100.0,
                        Config.lockRadiusKeyDisplay
                    )
                end
            end
            if IsUsingParam and IsUsingParam.set then
                pcall(CallParamSet, IsUsingParam, false)
            end
            return
        end

        local fieldsMap, fieldCount = InspectDeformationParamsStruct(false)
        local gs = GetAstroGameState(controller)
        local pawn = GetLocalPawn(controller)

        -- 始终先屏蔽原版歪斜整平（即使在客机节流跳过帧中也绝不漏出一帧歪斜土块）
        local okSuppress, errSuppress = false, nil
        if IsUsingParam and IsUsingParam.set then
            okSuppress, errSuppress = pcall(CallParamSet, IsUsingParam, false)
        else
            errSuppress = "IsUsingParam.set unavailable"
        end
        if started and StartedParam and StartedParam.set then
            pcall(CallParamSet, StartedParam, false)
        end

        -- 判定权威端（房主 / 单人）vs 联机客机
        local isAuthority = true
        local okAuth, authVal = pcall(CallHasAuthorityRaw, controller, gs)
        if okAuth and type(authVal) == "boolean" then
            isAuthority = authVal
        end

        local dt = 0.016
        if isAuthority then
            -- 房主 / 单人：每帧平滑提交，dt 夹紧在 [0.005, 0.05]
            if State.lastActiveDeformClock > 0 then
                local diff = now - State.lastActiveDeformClock
                if diff >= 0.005 and diff <= 0.05 then
                    dt = diff
                elseif diff > 0.05 then
                    dt = 0.05
                else
                    dt = 0.005
                end
            end
            State.lastActiveDeformClock = now
        else
            -- 联机客机：30Hz RPC 节流（累积 dt，夹紧在 [0.016, 0.08]）
            local accDt = (State.lastClientSubmitClock > 0) and (now - State.lastClientSubmitClock) or 1.0
            local isNewStroke = started or (State.lastClientSubmitClock == 0) or (accDt > STROKE_IDLE_RESET_SEC)
            if (not isNewStroke) and (accDt < CLIENT_SUBMIT_INTERVAL) then
                -- 未满 33ms 节流间隔：继续屏蔽原版歪斜提交，等待累积后一次发包
                return
            end
            if isNewStroke then
                dt = 0.033
            elseif accDt > 0.08 then
                dt = 0.08
            elseif accDt < 0.016 then
                dt = 0.016
            else
                dt = accDt
            end
            State.lastClientSubmitClock = now
            State.lastActiveDeformClock = now
        end

        local effectiveOp = opNum
        local wantSoilUse = (State.consumeSoil == true)
        local noResourceCollection = false
        local sedAvail = nil

        if wantSoilUse then
            local isCreative = IsCreativeModeActiveSafe(gs)
            if isCreative then
                noResourceCollection = IsCreativeNoResourceCollection(controller)
            else
                local hasSoil
                hasSoil, sedAvail = HasSoilForAdditiveFlatten(tool, State.activeDeformLogCount < 10)
                if not hasSoil then
                    if opNum == 2 then
                        -- 原版生存空罐手感：仅削高攒土、不凭空填洼
                        effectiveOp = 7
                    elseif opNum == 8 then
                        -- 纯填土整平在无土时直接跳过提交（原版提交已屏蔽）
                        return
                    end
                end
            end
        end

        -- 客机统一以 Instigator=tool 调用 gs:DoDeformation 触发原生序列号 + 自动 RPC + 零延迟本地预测；
        -- 权威端按土壤开关路由（耗土传 tool，免土传 pawn）
        local localUseToolInstigator = wantSoilUse or (not isAuthority)
        local deformParams, scale, intensity, hardness, instTag = BuildDeformParamsTable(
            fieldsMap, fieldCount, tool, pawn, newPos, newNormal, effectiveOp, dt, localUseToolInstigator, noResourceCollection
        )

        local okCall, errCall = false, "no_target"
        local localOk, rpcOk = false, false
        local callPath = "UNKNOWN"
        local wantClientFreeSoilRpc = (not isAuthority) and (not wantSoilUse) and IsValidUObject(pawn)

        -- 使用重入守卫包裹主动调用，防止自己 Hook 自己重复计算
        State.inSelfDeformCall = true
        State.sawServerRpcInThisCall = false
        State.clientOverrideRpcPawn = wantClientFreeSoilRpc and pawn or nil
        State.lastRpcInstOverrideOk = nil

        if isAuthority then
            callPath = "HOST:DoDeformation"
            if IsValidUObject(gs) then
                okCall, errCall = pcall(CallGsDoDeformationRaw, gs, deformParams)
                localOk = okCall
            else
                errCall = "no_gamestate"
            end
        else
            -- 客机原生闭环：统一以 Instigator=tool 调用 gs:DoDeformation 触发原生序列号 + 自动 RPC + 零延迟本地预测；
            -- 免土壤模式下由 ServerDoDeformation Pre-Hook 将发往房主的副本 Instigator 原地替换为 pawn
            if IsValidUObject(gs) then
                local okL, errL = pcall(CallGsDoDeformationRaw, gs, deformParams)
                localOk = okL
                if not okL then
                    errCall = "local:" .. tostring(errL)
                end
            else
                errCall = "no_local_gamestate"
            end

            if State.sawServerRpcInThisCall then
                rpcOk = true
                callPath = wantClientFreeSoilRpc and "CLIENT:NativePredict(AutoRPC:FreeSoil)" or "CLIENT:NativePredict(AutoRPC)"
                okCall = localOk
                if wantClientFreeSoilRpc then
                    instTag = string.format("%s->rpc:pawn(%s)", tostring(instTag), tostring(State.lastRpcInstOverrideOk))
                end
            else
                -- 极端兜底：若内部未自动触发 ServerDoDeformation，再手动补发一次 RPC（免土模式切回 pawn 防房主误扣土）
                callPath = "CLIENT:LocalPredict+FallbackRPC"
                if wantClientFreeSoilRpc and (fieldsMap.Instigator ~= nil or fieldCount == 0) then
                    deformParams.Instigator = pawn
                    instTag = "tool->fallback:pawn"
                end
                if IsValidUObject(controller) and controller.ServerDoDeformation then
                    local okR, errR = pcall(CallControllerServerDeformRaw, controller, deformParams)
                    rpcOk = okR
                    if not okR then
                        errCall = tostring(errCall) .. "|rpc:" .. tostring(errR)
                    end
                else
                    errCall = tostring(errCall) .. "|no_controller_rpc"
                end
                okCall = (localOk and rpcOk)
            end
        end

        State.inSelfDeformCall = false
        State.clientOverrideRpcPawn = nil
        -- 调用完成后立即清空复用表中的 UObject 引用，防止跨帧持有悬空对象指针
        deformParams.Instigator = nil

        if okCall then
            if State.activeDeformLogCount < 10 then
                State.activeDeformLogCount = State.activeDeformLogCount + 1
                local opName = DEFORM_TYPE_NAMES[effectiveOp] or tostring(effectiveOp)
                local sedStr = (type(sedAvail) == "number") and string.format("%.3f", sedAvail) or "n/a"
                Log(string.format(
                    "主动 %s #%d [%s] ok=%s(L:%s R:%s) suppress=%s(%s) | soil=%s effOp=%d sed=%s inst=%s | d=%.2f->R=%.2f dt=%.3f s=%.1f i=%.2f h=%d mat=%s seq=%s | pos=%s n=%s | tool(%s/%s) hit(%s/%s)",
                    callPath, State.activeDeformLogCount, opName, tostring(okCall), tostring(localOk), tostring(rpcOk),
                    tostring(okSuppress), tostring(errSuppress),
                    tostring(wantSoilUse), effectiveOp, sedStr, tostring(instTag),
                    d, targetR, dt, scale, intensity, hardness, tostring(deformParams.MaterialIndex), tostring(deformParams.SequenceNumber),
                    FormatVec(newPos), FormatVec(newNormal),
                    tostring(okToolL), tostring(okToolN),
                    tostring(okHitIP), tostring(okHitIN)
                ), string.format(
                    "%s #%d [%s] ok=%s(L:%s R:%s) soil=%s effOp=%d sed=%s inst=%s dt=%.3f mat=%s",
                    callPath, State.activeDeformLogCount, opName, tostring(okCall), tostring(localOk), tostring(rpcOk),
                    tostring(wantSoilUse), effectiveOp, sedStr, tostring(instTag), dt, tostring(deformParams.MaterialIndex)
                ))
            end
        elseif (now - State.lastErrorLogClock) >= 2.0 then
            State.lastErrorLogClock = now
            local opName = DEFORM_TYPE_NAMES[effectiveOp] or tostring(effectiveOp)
            Log(string.format(
                "主动变形失败 %s [%s] err=%s (L:%s R:%s) | soil=%s effOp=%d inst=%s d=%.2f->R=%.2f dt=%.3f seq=%s",
                callPath, opName, tostring(errCall), tostring(localOk), tostring(rpcOk),
                tostring(wantSoilUse), effectiveOp, tostring(instTag), d, targetR, dt, tostring(deformParams.SequenceNumber)
            ), string.format(
                "FAIL %s [%s] err=%s",
                callPath, opName, tostring(errCall)
            ))
        end
    end
end

-- 具名回调：/Script/Astro.AstroPlayerController:ServerDoDeformation
-- 1) 标记 gs:DoDeformation 内部已触发自动 RPC，防双发；
-- 2) 客机免土壤模式下，将即将序列化发往房主的 params 副本 Instigator 原地替换为 pawn（不干扰本地预测与原生序列号）
local function OnServerDoDeformation(Context, ParamsParam)
    if not State.inSelfDeformCall then return end
    State.sawServerRpcInThisCall = true

    local overridePawn = State.clientOverrideRpcPawn
    if overridePawn == nil or not IsValidUObject(overridePawn) then return end

    local pStruct = UnwrapParam(ParamsParam)
    if pStruct == nil then
        State.lastRpcInstOverrideOk = false
        return
    end

    local okWrite = pcall(WriteStructInstigatorRaw, pStruct, overridePawn)
    if not okWrite then
        State.lastRpcInstOverrideOk = false
        return
    end

    if State.activeDeformLogCount < 10 then
        local okRead, curInst = pcall(ReadStructInstigatorRaw, pStruct)
        if okRead and IsValidUObject(curInst) then
            local a1 = SafeGetAddress(curInst)
            local a2 = SafeGetAddress(overridePawn)
            State.lastRpcInstOverrideOk = (a1 ~= nil and a1 == a2)
        else
            State.lastRpcInstOverrideOk = true
        end
    else
        State.lastRpcInstOverrideOk = true
    end
end

-- 具名回调：/Script/Astro.DeformTool:ServerEndDeforming（O(1) 归属判断，避免队友松手触发 FindAllOf 全表扫描）
local function OnServerEndDeforming(Context)
    if State.radiusLocked or State.strokeRadius == nil then return end
    local ctxTool = UnwrapParam(Context)
    if not IsValidUObject(ctxTool) then return end
    local okOwn, ownCtrl = pcall(ReadOwningControllerRaw, ctxTool)
    if okOwn and IsValidUObject(ownCtrl) then
        if IsLocalController(ownCtrl) then
            State.strokeRadius = nil
        end
        return
    end
    local okChar, ownChar = pcall(ReadOwningCharacterRaw, ctxTool)
    if okChar and IsValidUObject(ownChar) then
        local localPawn = GetLocalPawn(State.cachedPC)
        if IsValidUObject(localPawn) then
            local a1 = SafeGetAddress(ownChar)
            local a2 = SafeGetAddress(localPawn)
            if a1 ~= nil and a1 == a2 then
                State.strokeRadius = nil
            end
        end
    end
end

local function SetupHooks()
    -- 1. 客机原生同步防双发 + 免土壤 RPC Instigator 替换（外层具名 pcall 异常隔离）
    TryRegisterHook("ServerDoDeformation", "/Script/Astro.AstroPlayerController:ServerDoDeformation",
        function(Context, ParamsParam)
            local ok, err = pcall(OnServerDoDeformation, Context, ParamsParam)
            if not ok then
                Log("ServerDoDeformation Hook 异常: " .. tostring(err),
                    "ERR ServerDoDeformation: " .. tostring(err))
            end
        end
    )

    -- 2. 笔划结束（外层具名 pcall 异常隔离）
    TryRegisterHook("ServerEndDeforming", "/Script/Astro.DeformTool:ServerEndDeforming",
        function(Context)
            local ok, err = pcall(OnServerEndDeforming, Context)
            if not ok then
                Log("ServerEndDeforming Hook 异常: " .. tostring(err),
                    "ERR ServerEndDeforming: " .. tostring(err))
            end
        end
    )

    -- 3. 核心拦截点：/Script/Astro.DeformTool:HandleTerrainTool
    TryRegisterHook("HandleTerrainTool", "/Script/Astro.DeformTool:HandleTerrainTool",
        function(Context, ControllerParam, ToolHitParam, ClickResultParam, StartedParam, EndedParam, IsUsingParam, JustActivatedParam, CanUseParam)
            local ok, err = pcall(OnHandleTerrainTool, Context, ControllerParam, ToolHitParam, ClickResultParam, StartedParam, EndedParam, IsUsingParam, JustActivatedParam, CanUseParam)
            if not ok then
                Log("HandleTerrainTool Hook 异常: " .. tostring(err),
                    "ERR HandleTerrainTool: " .. tostring(err))
            end
        end
    )
end

-- ============================================================
-- 热键防抖与处理函数（防抖与状态读写全部严格收拢在 GameThread 具名函数内）
-- ============================================================
local KEY_DEBOUNCE_SEC = 0.25

local function CheckKeyDebounce(keyName)
    local now = os.clock()
    local prev = State.lastKeyClock[keyName] or -10
    if (now - prev) < KEY_DEBOUNCE_SEC then
        return false
    end
    State.lastKeyClock[keyName] = now
    return true
end

local function ToggleEnabledOnGameThread()
    if not CheckKeyDebounce("toggle") then return end
    SetupHooks() -- 确保延迟加载场景下所有 Hook 已就绪
    local pc = GetLocalPlayerController()
    GetAstroGameState(pc)
    SyncCurrentPlanetState(pc)
    State.enabled = not State.enabled
    if not State.radiusLocked then
        State.strokeRadius = nil
    end
    if State.enabled then
        State.activeDeformLogCount = 0
        State.lastActiveDeformClock = 0
        State.lastClientSubmitClock = 0
        InspectDeformationParamsStruct(false)
        Log(string.format("连续球面整平已【开启】(%s)", Config.toggleKeyDisplay),
            string.format("Spherical Flatten: ON (%s)", Config.toggleKeyDisplay))
        if State.radiusLocked and State.lockedRadius then
            ShowLocalizedToast("toggle_on_locked", ASTRO_COLOR.GoGreen, ASTRO_SOUND.Enable, pc, State.lockedRadius / 100.0)
        else
            ShowLocalizedToast("toggle_on_auto", ASTRO_COLOR.GoGreen, ASTRO_SOUND.Enable, pc, Config.lockRadiusKeyDisplay)
        end
    else
        Log(string.format("连续球面整平已【关闭】(%s)，已恢复原版行为", Config.toggleKeyDisplay),
            string.format("Spherical Flatten: OFF (%s)", Config.toggleKeyDisplay))
        ShowLocalizedToast("toggle_off", ASTRO_COLOR.SilverGray, ASTRO_SOUND.Disable, pc)
    end
end

local function ToggleEnabled()
    ExecuteInGameThread(ToggleEnabledOnGameThread)
end

local function ToggleRadiusLockOnGameThread()
    if not CheckKeyDebounce("lock") then return end
    SetupHooks()
    local pc = GetLocalPlayerController()
    GetAstroGameState(pc)
    SyncCurrentPlanetState(pc)
    if State.radiusLocked then
        State.radiusLocked = false
        State.lockedRadius = nil
        State.strokeRadius = nil
        Log(string.format("基准海拔锁定已【解除】(%s)，下次整平将自动取落笔点海拔", Config.lockRadiusKeyDisplay),
            string.format("Altitude Lock: UNLOCKED (%s)", Config.lockRadiusKeyDisplay))
        ShowLocalizedToast("lock_cleared", ASTRO_COLOR.SilverGray, ASTRO_SOUND.Unlock, pc)
        return
    end

    local pos, src = SampleAimLocation(pc)
    if not pos then
        Log("锁高失败: 未能获取到地形工具瞄准点或玩家位置，请进入存档后重试",
            "Altitude Lock FAILED: no aim/pawn position")
        ShowLocalizedToast("lock_fail_no_aim", ASTRO_COLOR.AlertRed, ASTRO_SOUND.Alert, pc)
        return
    end

    local center, planetName = GetPlanetCenter(pos, pc)
    if not center then
        Log("锁高失败: 未能获取到当前所在星球 SolarBody 球心",
            "Altitude Lock FAILED: no SolarBody center")
        ShowLocalizedToast("lock_fail_no_planet", ASTRO_COLOR.AlertRed, ASTRO_SOUND.Alert, pc)
        return
    end

    local r = VecDist(pos, center)
    if r < 1.0 then
        Log("锁高失败: 计算海拔半径异常 r=" .. tostring(r),
            "Altitude Lock FAILED: invalid radius")
        ShowLocalizedToast("lock_fail_invalid_r", ASTRO_COLOR.AlertRed, ASTRO_SOUND.Alert, pc)
        return
    end

    State.radiusLocked = true
    State.lockedRadius = r
    State.strokeRadius = r
    Log(string.format(
        "基准海拔已【锁定】(%s) R = %.2f (cm) | 来源=%s | 采样点=%s | 星球=%s | 球心=%s",
        Config.lockRadiusKeyDisplay, r, tostring(src), FormatVec(pos), tostring(planetName), FormatVec(center)
    ), string.format("Altitude Lock: LOCKED R = %.2f (%s)", r, tostring(src)))
    ShowLocalizedToast("lock_on", ASTRO_COLOR.OxygenBlue, ASTRO_SOUND.Lock, pc, r / 100.0)
end

local function ToggleRadiusLock()
    ExecuteInGameThread(ToggleRadiusLockOnGameThread)
end

local function ToggleSoilConsumptionOnGameThread()
    if not CheckKeyDebounce("soil") then return end
    SetupHooks()
    local pc = GetLocalPlayerController()
    GetAstroGameState(pc)
    SyncCurrentPlanetState(pc)
    State.consumeSoil = not State.consumeSoil
    State.activeDeformLogCount = 0
    if State.consumeSoil then
        Log(string.format("土壤消耗模式已【开启】(%s)：按原版耗土、攒土与采矿", Config.soilToggleKeyDisplay),
            string.format("Soil consumption: ON (%s)", Config.soilToggleKeyDisplay))
        ShowLocalizedToast("soil_on", ASTRO_COLOR.GoGreen, ASTRO_SOUND.Enable, pc)
    else
        Log(string.format("土壤消耗模式已【关闭】(%s)：免土壤模式（不耗土、不吸杂矿）", Config.soilToggleKeyDisplay),
            string.format("Soil consumption: OFF (%s)", Config.soilToggleKeyDisplay))
        ShowLocalizedToast("soil_off", ASTRO_COLOR.GoldenYellow, ASTRO_SOUND.Disable, pc)
    end
end

local function ToggleSoilConsumption()
    ExecuteInGameThread(ToggleSoilConsumptionOnGameThread)
end

local function TriggerReflectionDumpOnGameThread()
    if not CheckKeyDebounce("dump") then return end
    SetupHooks()
    RunReflectionDump()
    ShowLocalizedToast("dump_saved", ASTRO_COLOR.AstroBlue, ASTRO_SOUND.Lock)
end

local function TriggerReflectionDump()
    ExecuteInGameThread(TriggerReflectionDumpOnGameThread)
end

-- ============================================================
-- 初始化入口
-- ============================================================
RotateLogIfNeeded()
LoadUserConfig()
Log(string.format("%s v%s 已加载 | lang=%s | soil=%s soilKey=%s | %s=开关 %s=锁高 %s=反射导出 | 日志: %s",
    MOD_NAME, MOD_VERSION, Config.language,
    tostring(Config.consumeSoil), Config.soilToggleKeyDisplay,
    Config.toggleKeyDisplay, Config.lockRadiusKeyDisplay, Config.dumpKeyDisplay, LOG_PATH),
    string.format("Loaded v%s (lang=%s, soil=%s, soilKey=%s, Toggle=%s, Lock=%s, Dump=%s)",
        MOD_VERSION, Config.language,
        tostring(Config.consumeSoil), Config.soilToggleKeyDisplay,
        Config.toggleKeyDisplay, Config.lockRadiusKeyDisplay, Config.dumpKeyDisplay))
for _, w in ipairs(Config.warnings) do
    Log("配置提示: " .. w, "Config WARN: " .. w)
end

SetupHooks()

-- 注册热键（Key 为 UE4SS C++ 内置全局枚举）
if Config.toggleKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.toggleKeyCode, ToggleEnabled)
end
if Config.lockRadiusKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.lockRadiusKeyCode, ToggleRadiusLock)
end
if Config.dumpKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.dumpKeyCode, TriggerReflectionDump)
end
if Config.soilToggleKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.soilToggleKeyCode, ToggleSoilConsumption)
end

-- 兼容存档中途按 Ctrl+R 热重载：将所有 UObject 探测严格放入 GameThread 具名函数，防止顶层并发竞争
local function InitBaselineInner()
    local pc = GetLocalPlayerController()
    GetAstroGameState(pc)
    SyncCurrentPlanetState(pc)
    if IsValidUObject(pc) and State.lastPlanetCenter ~= nil and IsValidUObject(GetLocalDeformTool(pc)) then
        Log("检测到存档局内热重载完成，球面整平已重置为默认关闭",
            "In-game hot reload complete -> Spherical Flatten reset to OFF")
        ShowLocalizedToast("hot_reloaded", ASTRO_COLOR.AstroBlue, ASTRO_SOUND.Unlock, pc, Config.toggleKeyDisplay)
    end
end

local function InitBaselineOnGameThread()
    pcall(InitBaselineInner)
end

pcall(ExecuteInGameThread, InitBaselineOnGameThread)
