-- SphericalFlatten: 《Astroneer（异星探险家）》连续等高球面整平插件
-- 目标版本: 1.47.12.0 Shipping (UE 4.27) / UE4SS v4.0.0
-- 运行方式: 仅房主本地加载，朋友零安装，不修改游戏资源包与存档格式。
--
-- 热键:
--   Insert (INS)  开关连续等高球面整平（默认关闭）
--   Home          锁定/解锁当前基准海拔半径 R
--   PageUp        导出 DeformTool / AstroPlayerController / SolarBody / DeformationParamsT2 反射诊断日志
--   Ctrl+R  UE4SS 热重载 Lua 脚本（已开启 EnableHotReloadSystem = 1）

local MOD_NAME = "SphericalFlatten"
local MOD_VERSION = "0.6.0"

-- 客机联机 RPC 节流间隔（约 30Hz）与跨星球安全熔断阈值（100m = 10000cm）
local CLIENT_SUBMIT_INTERVAL = 0.033
local MAX_ALTITUDE_DELTA_CM = 10000.0

-- 前向声明（供 GetPlanetCenter 在切换星球时安全更新状态文件）
local WriteStatusFile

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
local STATUS_PATH = MOD_DIR .. "status.txt"

-- 全局状态（使用表收拢，便于热重载时清晰重置）
local State = {
    enabled = false,           -- Insert 总开关
    radiusLocked = false,      -- Home 是否锁定基准海拔
    lockedRadius = nil,        -- 锁定的球心距离 R（厘米，UE 单位）
    strokeRadius = nil,        -- 单笔划临时基准半径 R
    lastDeformClock = 0,       -- 上次整平调用的 os.clock()，用于未锁高时超时自动新起笔划
    lastAimLocation = nil,     -- 最近一次采集到的地形工具目标点 {X, Y, Z}
    lastAimClock = 0,          -- 最近目标点时间戳
    lastPlanetCenter = nil,        -- 最近缓存的球心 {X, Y, Z}
    lastPlanetName = nil,          -- 最近所在星球名称
    lockedPlanetName = nil,        -- 锁定基准海拔时所在的星球名称（防跨星球误用旧半径）
    inSelfDeformCall = false,      -- 主动调用 DoDeformation / ServerDoDeformation 重入守卫
    sawServerRpcInThisCall = false, -- 客机预测时检测游戏内部是否已自动发送 ServerDoDeformation
    lastClientSubmitClock = 0,     -- 客机 30Hz 节流时间戳
    lastFuseWarnClock = 0,         -- 100m 熔断警告限频时间戳
    dumpedParamsOnce = false,      -- 是否已经打印过一次 FDeformationParamsT2 实际字段
    dumpedGameStateDeformOnce = false, -- 是否已经捕获过一次 AstroGameState:DoDeformation
    dumpedTargetOnce = false,      -- 是否已经打印过一次 ServerDoDeformTarget 参数信息
    dumpedToolHitOnce = false,     -- 是否已经打印过一次 toolHit (FHitResult) 实际字段
    dumpedClientDeformOnce = 0,    -- 只读探针：记录前 3 次 ClientDoDeformation 字段
    deformLogCount = 0,            -- 调试计数：记录前几次 ServerDoDeformation 改写详情
    gsDeformLogCount = 0,          -- 调试计数：记录前 10 次 AstroGameState:DoDeformation 改写详情
    handleUsingLogCount = 0,       -- 调试计数：记录前 3 次 HandleTerrainTool isUsing=true 改写详情
    handleStartedLogCount = 0,     -- 调试计数：记录前 3 次 HandleTerrainTool started=true 详情
    localFlattenClock = 0,         -- 本地玩家在 HandleTerrainTool 中执行整平的最近时间戳
    deformStructInspected = false, -- 是否已经检查过 /Script/Terrain2.DeformationParamsT2 字段结构
    deformStructFields = {},       -- 字段名 -> 类型名映射（仅填充真实存在的字段，防 UE4SS 报错）
    deformStructFieldCount = 0,    -- 探测到的真实字段数量
    deformSeq = 0,                 -- 主动调用 DoDeformation 的递增序列号
    lastActiveDeformClock = 0,     -- 上次主动调用 DoDeformation 的时间戳（用于估算 dt）
    activeDeformLogCount = 0,      -- 调试计数：记录前 10 次主动 DoDeformation 调用详情
    lastKeyClock = {},             -- 热键防抖时间戳表（250ms）
    hooksRegistered = {},          -- 已成功注册的 Hook 映射表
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
-- 通用安全工具
-- ============================================================
local function IsValidUObject(obj)
    if obj == nil then return false end
    local ok, valid = pcall(function()
        return obj:IsValid()
    end)
    return ok and valid == true
end

local function SafeGetFullName(obj)
    if not IsValidUObject(obj) then return "<invalid>" end
    local ok, name = pcall(function() return obj:GetFullName() end)
    if ok and name then return tostring(name) end
    return "<unknown>"
end

local function SafeReadVec(vec)
    if vec == nil then return nil end
    local ok, x, y, z = pcall(function()
        return vec.X, vec.Y, vec.Z
    end)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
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
    return VecLen(VecSub(a, b))
end

-- 安全写入 UE FVector 字段（优先原地修改 X/Y/Z，必要时通过表写回父对象）
local function SafeWriteVecField(container, fieldName, targetVec)
    local okInPlace = pcall(function()
        local f = container[fieldName]
        f.X = targetVec.X
        f.Y = targetVec.Y
        f.Z = targetVec.Z
    end)

    -- 回读校验，确保确实写进了底层结构体内存（而非临时拷贝）
    if okInPlace then
        local check = nil
        pcall(function() check = SafeReadVec(container[fieldName]) end)
        if check and VecDist(check, targetVec) < 0.05 then
            return true, "inplace"
        end
    end

    -- 备用方案：整表赋值写回
    local okAssign = pcall(function()
        container[fieldName] = { X = targetVec.X, Y = targetVec.Y, Z = targetVec.Z }
    end)
    if okAssign then
        local check = nil
        pcall(function() check = SafeReadVec(container[fieldName]) end)
        if check and VecDist(check, targetVec) < 0.05 then
            return true, "assign"
        end
    end

    return false, "failed"
end

local function SafeToNumber(val)
    if type(val) == "number" then return val end
    local ok, n = pcall(function() return tonumber(val) end)
    if ok and type(n) == "number" then return n end
    local okGet, inner = pcall(function() return val:get() end)
    if okGet and type(inner) == "number" then return inner end
    return nil
end

-- 兼容 UE4SS RemoteUnrealParam 解包
local function UnwrapParam(p)
    if p == nil then return nil end
    local ok, val = pcall(function() return p:get() end)
    if ok and val ~= nil then
        return val
    end
    return p
end

-- 仅判断房主本地玩家控制器，防止联机误改朋友发来的地形操作
local function IsLocalController(pc)
    if not IsValidUObject(pc) then return false end
    local ok, isLocal = pcall(function()
        if pc.IsLocalPlayerController then
            return pc:IsLocalPlayerController()
        end
        return false
    end)
    if ok then
        return isLocal == true
    end
    -- 若缺少 IsLocalPlayerController 反射，保守比对 UEHelpers
    local okH, UEHelpers = pcall(require, "UEHelpers")
    if okH and UEHelpers and UEHelpers.GetPlayerController then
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
    local okH, UEHelpers = pcall(require, "UEHelpers")
    if okH and UEHelpers and UEHelpers.GetPlayerController then
        local ok, pc = pcall(UEHelpers.GetPlayerController)
        if ok and IsValidUObject(pc) then
            return pc
        end
    end
    local okFind, controllers = pcall(FindAllOf, "AstroPlayerController")
    if okFind and controllers then
        for _, pc in ipairs(controllers) do
            if IsLocalController(pc) then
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
    local okFind, tools = pcall(FindAllOf, "DeformTool")
    if okFind and tools then
        for _, t in ipairs(tools) do
            if IsValidUObject(t) then
                local name = SafeGetFullName(t)
                if not name:find("Default__") then
                    return t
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
        State.lastClientSubmitClock = 0
        State.lastActiveDeformClock = 0
        if State.radiusLocked then
            State.radiusLocked = false
            State.lockedRadius = nil
            State.lockedPlanetName = nil
            Log("跨星球安全保护: 已自动解除旧星球基准海拔锁定",
                "Planet changed -> auto unlocked altitude")
            if WriteStatusFile then
                WriteStatusFile("检测到切换星球，已自动解除旧海拔锁定")
            end
        end
    end
    State.lastPlanetCenter = newCenter
    State.lastPlanetName = newPlanetName
end

-- 获取当前所在星球球心 C（厘米）
local function GetPlanetCenter(refPos, pc)
    -- 优先级 1：从本地角色 LocalSolarBody 读取（每次实时校验 IsValid，不长期缓存 UObject 指针）
    local pawn = GetLocalPawn(pc)
    if IsValidUObject(pawn) then
        local okBody, body = pcall(function()
            local b = pawn.LocalSolarBody
            if not IsValidUObject(b) and pawn.GetLocalSolarBody then
                b = pawn:GetLocalSolarBody()
            end
            return b
        end)
        if okBody and IsValidUObject(body) then
            local c = GetSolarBodyCenterVec(body)
            if c then
                local bName = SafeGetFullName(body)
                HandlePlanetChange(bName, c)
                return c, bName
            end
        end
    end

    -- 优先级 2：遍历 AstroPlanet / SolarBody 挑选距离参考点最近的球体
    local bestCenter, bestDist, bestName = nil, math.huge, nil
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
                                end
                            else
                                bestCenter = c
                                bestName = fullName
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
        return bestCenter, bestName
    end

    return State.lastPlanetCenter, State.lastPlanetName
end

-- 采样用于 Home 锁高的当前目标位置（优先 toolHit 实时缓存，其次 tool.HitLocation，再其次 GetDeformLocation，最后回退玩家位置）
local function SampleAimLocation(pc)
    local now = os.clock()
    -- 1. 若最近 1.5 秒内 HandleTerrainTool Hook 捕获过 toolHit 瞄准点，优先使用
    if State.lastAimLocation and (now - State.lastAimClock) < 1.5 then
        return State.lastAimLocation, "hook_cache"
    end

    -- 2. 直接查询本地 DeformTool 的真实属性 HitLocation / 方法 GetDeformLocation
    local tool = GetLocalDeformTool(pc)
    if IsValidUObject(tool) then
        local okHit, hv = pcall(function() return SafeReadVec(tool.HitLocation) end)
        if okHit and hv and VecLen(hv) > 1.0 then
            return hv, "DeformTool.HitLocation"
        end
        local okFn, fv = pcall(function() return SafeReadVec(tool:GetDeformLocation()) end)
        if okFn and fv and VecLen(fv) > 1.0 then
            return fv, "DeformTool:GetDeformLocation"
        end
    end

    -- 3. 回退使用本地角色坐标
    local pawn = GetLocalPawn(pc)
    local pLoc = GetActorLocationVec(pawn)
    if pLoc then
        return pLoc, "Pawn:K2_GetActorLocation"
    end

    return nil, "none"
end

-- ============================================================
-- 反射结构探测与 PageUp 诊断导出
-- ============================================================
local function ProbeDeformParamsFields(paramsObj)
    local fields = {}
    -- 先尝试反射遍历 UStruct 属性（部分 UE4SS 版本对 Struct 实例支持 GetStruct/ForEachProperty）
    local okEach = pcall(function()
        if paramsObj.ForEachProperty then
            paramsObj:ForEachProperty(function(prop)
                local pName = prop:GetFName():ToString()
                local pClass = prop:GetClass():GetFName():ToString()
                table.insert(fields, pName .. ":" .. pClass)
            end)
        end
    end)

    -- 补充显式字段探测（确保即使 ForEachProperty 不可用也能看到关键字段）
    if #fields == 0 then
        local candidates = {
            "Instigator", "Location", "Center", "Normal", "DeformationNormal",
            "DeltaTime", "Intensity", "Scale", "Radius", "Shape", "Operation",
            "SequenceNumber", "HardnessPenetration", "ForceRemoveDecorators",
            "CreativeModeNoResourceCollection", "bUseAlternatePolygonization",
            "bEasyUnbury", "bForceUnburyWithNoDeformationEvent", "AutoCreateResourceEfficiency",
            "MaterialIndex", "MaterialOverride"
        }
        for _, name in ipairs(candidates) do
            local ok, val = pcall(function() return paramsObj[name] end)
            if ok and val ~= nil then
                local vStr = tostring(val)
                local vec = SafeReadVec(val)
                if vec then
                    vStr = FormatVec(vec)
                end
                table.insert(fields, string.format("%s=%s(%s)", name, vStr, type(val)))
            end
        end
    end

    Log("探测到 FDeformationParamsT2 字段: " .. table.concat(fields, ", "),
        "FDeformationParamsT2 fields: " .. table.concat(fields, ", "))
end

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
-- 核心球面整平数学计算
-- ============================================================
local function ComputeSphericalTarget(pos, center)
    local v = VecSub(pos, center)
    local d = VecLen(v)
    if d < 1.0 then
        return nil, nil, d, nil
    end

    local targetR
    if State.radiusLocked and State.lockedRadius and State.lockedRadius > 1.0 then
        targetR = State.lockedRadius
    else
        if State.strokeRadius == nil then
            State.strokeRadius = d
            Log(string.format("新整平笔划自动基准半径 R = %.2f (cm)", targetR or d),
                string.format("New stroke R = %.2f", d))
        end
        targetR = State.strokeRadius
    end

    local n = VecScale(v, 1.0 / d)
    local spherePos = VecAdd(center, VecScale(n, targetR))
    return n, spherePos, d, targetR
end

-- ============================================================
-- Hook 回调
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

-- 检查 FDeformationParamsT2 是否属于房主本地玩家（防止联机误改队友操作）
local function IsLocalDeformInstigator(params, pc)
    local inst = nil
    pcall(function() inst = params.Instigator end)
    if inst ~= nil and IsValidUObject(inst) then
        local instName = SafeGetFullName(inst)
        local localNames = {}
        local pawn = GetLocalPawn(pc)
        local tool = GetLocalDeformTool(pc)
        if IsValidUObject(pawn) then localNames[SafeGetFullName(pawn)] = true end
        if IsValidUObject(tool) then localNames[SafeGetFullName(tool)] = true end
        if IsValidUObject(pc) then localNames[SafeGetFullName(pc)] = true end
        return localNames[instName] == true
    end
    -- Instigator 为空时，仅在房主本地刚执行整平操作（0.5s 内）时介入
    return (os.clock() - State.localFlattenClock) < 0.5
end

-- 公共处理：将球面等高投影与天顶法线写入 FDeformationParamsT2
local function ApplySphericalToDeformParams(params, pc, sourceTag)
    if params == nil then return end

    -- 首次收到结构体时打印真实字段名，方便核对或热重载修正
    if not State.dumpedParamsOnce then
        State.dumpedParamsOnce = true
        ProbeDeformParamsFields(params)
    end

    -- 仅在开启总开关时介入
    if not State.enabled then return end

    -- 读取变形操作类型 Operation，非整平类一律原样放行
    local rawOp = nil
    pcall(function() rawOp = params.Operation end)
    local opNum = SafeToNumber(rawOp)
    if opNum == nil or not FLATTEN_OPS[opNum] then
        return
    end

    -- 联机队友防误伤校验
    if not IsLocalDeformInstigator(params, pc) then
        return
    end

    -- 读取目标位置字段（兼容 Location / Center）
    local locField = nil
    local pos = nil
    for _, cand in ipairs({ "Location", "Center" }) do
        local okRead, v = pcall(function() return SafeReadVec(params[cand]) end)
        if okRead and v then
            locField = cand
            pos = v
            break
        end
    end
    if not pos or not locField then
        if State.gsDeformLogCount < 5 then
            State.gsDeformLogCount = State.gsDeformLogCount + 1
            Log("警告(" .. sourceTag .. "): 未找到 Location/Center 字段，跳过本次改写",
                "WARN: Location/Center missing")
        end
        return
    end

    -- 缓存最近瞄准点供 Home 锁高
    State.lastAimLocation = pos
    State.lastAimClock = os.clock()

    -- 未锁高且距上次整平超过阈值，视作新笔划重置 strokeRadius
    local now = os.clock()
    if not State.radiusLocked and (now - State.lastDeformClock) > STROKE_IDLE_RESET_SEC then
        State.strokeRadius = nil
    end
    State.lastDeformClock = now

    -- 获取当前星球球心
    local center = GetPlanetCenter(pos, pc)
    if not center then
        if State.gsDeformLogCount < 5 then
            State.gsDeformLogCount = State.gsDeformLogCount + 1
            Log("警告(" .. sourceTag .. "): 未获取到星球球心 SolarBody，跳过本次改写",
                "WARN: SolarBody center missing")
        end
        return
    end

    -- 计算球面天顶法线与等高球面投影点
    local newNormal, newPos, curDist, targetR = ComputeSphericalTarget(pos, center)
    if not newNormal or not newPos then
        return
    end

    -- 读出修改前法线以便日志核对
    local oldNormal = nil
    pcall(function() oldNormal = SafeReadVec(params.Normal) end)

    -- 写回 Normal（若存在 DeformationNormal 也一并写回）与 Location/Center
    local okN, modeN = SafeWriteVecField(params, "Normal", newNormal)
    local okDN, modeDN = false, "skip"
    pcall(function()
        if params.DeformationNormal ~= nil then
            okDN, modeDN = SafeWriteVecField(params, "DeformationNormal", newNormal)
        end
    end)
    local okL, modeL = SafeWriteVecField(params, locField, newPos)

    local isGS = (sourceTag == "GameState:DoDeformation")
    local count = isGS and State.gsDeformLogCount or State.deformLogCount
    local limit = isGS and 10 or 5
    if count < limit then
        if isGS then
            State.gsDeformLogCount = count + 1
        else
            State.deformLogCount = count + 1
        end
        local opName = DEFORM_TYPE_NAMES[opNum] or tostring(opNum)
        Log(string.format(
            "%s 整平改写 #%d [%s] d=%.2f -> R=%.2f | pos(%s): %s -> %s [%s/%s] | n: %s -> %s [%s/%s] | dn:[%s/%s]",
            sourceTag, count + 1, opName, curDist, targetR, locField,
            FormatVec(pos), FormatVec(newPos), tostring(okL), tostring(modeL),
            FormatVec(oldNormal), FormatVec(newNormal), tostring(okN), tostring(modeN),
            tostring(okDN), tostring(modeDN)
        ), string.format(
            "%s #%d [%s] d=%.1f->R=%.1f (L:%s/%s N:%s/%s)",
            sourceTag, count + 1, opName, curDist, targetR,
            tostring(okL), tostring(modeL), tostring(okN), tostring(modeN)
        ))
    end
end

-- ============================================================
-- v0.4.0 主动构造 FDeformationParamsT2 并调用 AstroGameState:DoDeformation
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

local function GetAstroGameState(pc)
    local okList, list = pcall(FindAllOf, "AstroGameState")
    if okList and list then
        for _, gs in ipairs(list) do
            if IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                return gs
            end
        end
    end
    -- 回退：从 World.GameState 获取
    local okH, UEHelpers = pcall(require, "UEHelpers")
    if okH and UEHelpers and UEHelpers.GetWorld then
        local okW, w = pcall(UEHelpers.GetWorld)
        if okW and IsValidUObject(w) then
            local okGS, gs = pcall(function() return w.GameState end)
            if okGS and IsValidUObject(gs) then
                return gs
            end
        end
    end
    if IsValidUObject(pc) then
        local okW2, w2 = pcall(function() return pc:GetWorld() end)
        if okW2 and IsValidUObject(w2) then
            local okGS2, gs2 = pcall(function() return w2.GameState end)
            if okGS2 and IsValidUObject(gs2) then
                return gs2
            end
        end
    end
    return nil
end

local function BuildDeformParamsTable(fieldsMap, fieldCount, tool, pawn, newPos, newNormal, opNum, dt)
    local useAllDefaults = (fieldCount == 0)
    local function Has(name)
        return useAllDefaults or (fieldsMap[name] ~= nil)
    end

    local scale = 350.0
    pcall(function()
        if tool.GetEffectiveBrushScale then
            local s = tool:GetEffectiveBrushScale()
            if type(s) == "number" and s > 10.0 then scale = s end
        elseif type(tool.BaseBrushDeformationScale) == "number" and tool.BaseBrushDeformationScale > 10.0 then
            scale = tool.BaseBrushDeformationScale
        end
    end)

    local intensity = 0.5
    pcall(function()
        if tool.GetEffectiveDeformationIntensity then
            local it = tool:GetEffectiveDeformationIntensity()
            if type(it) == "number" and it > 0.0 then intensity = it end
        elseif type(tool.BaseDeformationItensity) == "number" and tool.BaseDeformationItensity > 0.0 then
            intensity = tool.BaseDeformationItensity
        end
    end)

    local hardness = 0
    pcall(function()
        if tool.AuthorityGetEffectiveHardnessTier then
            local h = tool:AuthorityGetEffectiveHardnessTier()
            if type(h) == "number" then hardness = math.floor(h) end
        end
    end)

    State.deformSeq = State.deformSeq + 1
    local t = {}

    if Has("Instigator") and IsValidUObject(pawn) then t.Instigator = pawn end
    if Has("Location") then t.Location = { X = newPos.X, Y = newPos.Y, Z = newPos.Z } end
    if Has("Center") then t.Center = { X = newPos.X, Y = newPos.Y, Z = newPos.Z } end
    if Has("Normal") then t.Normal = { X = newNormal.X, Y = newNormal.Y, Z = newNormal.Z } end
    if Has("DeformationNormal") then t.DeformationNormal = { X = newNormal.X, Y = newNormal.Y, Z = newNormal.Z } end
    if Has("Operation") then t.Operation = opNum end
    if Has("Shape") then t.Shape = 0 end
    if Has("Scale") then t.Scale = scale end
    if Has("Intensity") then t.Intensity = intensity end
    if Has("DeltaTime") then t.DeltaTime = dt end
    if Has("HardnessPenetration") then t.HardnessPenetration = hardness end
    if Has("SequenceNumber") then t.SequenceNumber = (State.deformSeq % 65535) + 1 end
    if Has("MaterialIndex") then t.MaterialIndex = -1 end
    if Has("ForceRemoveDecorators") then t.ForceRemoveDecorators = false end
    if Has("CreativeModeNoResourceCollection") then t.CreativeModeNoResourceCollection = false end
    if Has("bUseAlternatePolygonization") then t.bUseAlternatePolygonization = false end
    if Has("bEasyUnbury") then t.bEasyUnbury = false end
    if Has("bForceUnburyWithNoDeformationEvent") then t.bForceUnburyWithNoDeformationEvent = false end
    if Has("AutoCreateResourceEfficiency") then t.AutoCreateResourceEfficiency = 0.0 end

    return t, scale, intensity, hardness
end

-- ============================================================
-- v0.5.1 零侵入状态文件落盘（供外部鼠标穿透状态浮窗 overlay.ps1 实时读取）
-- 注意：v0.5.0 曾尝试调用 ClientEnqueueNotification 原生 Toast 导致 C++ 空指针闪退，
--       现已彻底移除所有游戏 UI RPC 调用，保证 100% 稳定不崩溃。
-- ============================================================
WriteStatusFile = function(eventText)
    local radiusM = ""
    if State.radiusLocked and State.lockedRadius and State.lockedRadius > 1.0 then
        radiusM = string.format("%.2f", State.lockedRadius / 100.0)
    end
    local cleanEvent = tostring(eventText or ""):gsub("[\r\n]+", " ")
    local content = table.concat({
        "version=" .. MOD_VERSION,
        "enabled=" .. (State.enabled and "1" or "0"),
        "locked=" .. (State.radiusLocked and "1" or "0"),
        "radius_m=" .. radiusM,
        "event=" .. cleanEvent,
        "ts=" .. os.date("%Y-%m-%d %H:%M:%S"),
    }, "\n") .. "\n"

    pcall(function()
        local f = io.open(STATUS_PATH, "w")
        if f then
            f:write(content)
            f:close()
        end
    end)
end

local function SetupHooks()
    -- 0. 全游戏地形变形真正总闸门（v0.3.0）：/Script/Astro.AstroGameState:DoDeformation
    TryRegisterHook("GameStateDoDeformation", "/Script/Astro.AstroGameState:DoDeformation",
        function(Context, ParamsParam, Arg2Param)
            -- 重入守卫：跳过本插件自己主动调用的 DoDeformation
            if State.inSelfDeformCall then return end
            local ok, err = pcall(function()
                local params = UnwrapParam(ParamsParam)
                local pc = GetLocalPlayerController()

                -- 首次捕获时诊断参数类型（兜底确认 FDeformationParamsT2 在哪个参数位）
                if not State.dumpedGameStateDeformOnce then
                    State.dumpedGameStateDeformOnce = true
                    local a2 = UnwrapParam(Arg2Param)
                    Log(string.format("首次捕获 AstroGameState:DoDeformation | arg1=%s (%s) | arg2=%s (%s)",
                        tostring(params), type(params), tostring(a2), type(a2)),
                        "Captured AstroGameState:DoDeformation")
                end

                -- 若 arg1 不是预期结构体而 arg2 含 Operation 字段，自动回退
                if params == nil then
                    params = UnwrapParam(Arg2Param)
                end
                ApplySphericalToDeformParams(params, pc, "GameState:DoDeformation")
            end)
            if not ok then
                Log("AstroGameState:DoDeformation Hook 异常: " .. tostring(err),
                    "ERR GameState:DoDeformation: " .. tostring(err))
            end
        end
    )

    -- 1. 联机客户端地形变形 RPC：/Script/Astro.AstroPlayerController:ServerDoDeformation
    TryRegisterHook("ServerDoDeformation", "/Script/Astro.AstroPlayerController:ServerDoDeformation",
        function(Context, ParamsParam)
            -- 重入守卫：若处于客机主动本地预测期间，标记游戏已自动发过 RPC，防止重复发送双倍包
            if State.inSelfDeformCall then
                State.sawServerRpcInThisCall = true
                return
            end
            local ok, err = pcall(function()
                local pc = UnwrapParam(Context)
                -- 仅对房主本地玩家生效，绝不干扰联机队友提交的地形数据包
                if not IsLocalController(pc) then
                    return
                end
                local params = UnwrapParam(ParamsParam)
                ApplySphericalToDeformParams(params, pc, "ServerDoDeformation")
            end)
            if not ok then
                Log("ServerDoDeformation Hook 异常: " .. tostring(err),
                    "ERR ServerDoDeformation: " .. tostring(err))
            end
        end
    )

    -- 2. 笔划起止（仅作辅助诊断，不再在拖动中无条件重置 strokeRadius）
    TryRegisterHook("ServerBeginDeforming", "/Script/Astro.DeformTool:ServerBeginDeforming",
        function(Context)
        end
    )

    -- 3. 笔划结束：/Script/Astro.DeformTool:ServerEndDeforming
    TryRegisterHook("ServerEndDeforming", "/Script/Astro.DeformTool:ServerEndDeforming",
        function(Context)
            pcall(function()
                if not State.radiusLocked then
                    State.strokeRadius = nil
                end
            end)
        end
    )

    -- 4. 核心拦截点（v0.2.0 实测反射主入口）：/Script/Astro.DeformTool:HandleTerrainTool
    --    真实签名：(Controller, toolHit, ClickResult, startedInteraction, endedInteraction, isUsingTool, justActivated, canUse)
    TryRegisterHook("HandleTerrainTool", "/Script/Astro.DeformTool:HandleTerrainTool",
        function(Context, ControllerParam, ToolHitParam, ClickResultParam, StartedParam, EndedParam, IsUsingParam, JustActivatedParam, CanUseParam)
            local ok, err = pcall(function()
                local tool = UnwrapParam(Context)
                if not IsValidUObject(tool) then return end

                local controller = UnwrapParam(ControllerParam)
                if IsValidUObject(controller) then
                    -- 仅对房主本地玩家生效，绝不干扰联机队友
                    if not IsLocalController(controller) then return end
                else
                    controller = GetLocalPlayerController()
                end

                -- Pre-Hook 开头先记录上一帧留在 tool 上的 HitLocation / HitNormal
                local prevHitLoc = nil
                local prevHitNorm = nil
                pcall(function() prevHitLoc = SafeReadVec(tool.HitLocation) end)
                pcall(function() prevHitNorm = SafeReadVec(tool.HitNormal) end)

                local toolHit = UnwrapParam(ToolHitParam)

                -- 首次捕获 toolHit (FHitResult) 时打印可读字段以便核对
                if toolHit ~= nil and not State.dumpedToolHitOnce then
                    State.dumpedToolHitOnce = true
                    local fields = {}
                    for _, fname in ipairs({ "Location", "ImpactPoint", "Normal", "ImpactNormal", "Distance", "bBlockingHit", "TraceStart", "TraceEnd" }) do
                        local okF, fv = pcall(function() return toolHit[fname] end)
                        if okF and fv ~= nil then
                            local vec = SafeReadVec(fv)
                            table.insert(fields, fname .. "=" .. (vec and FormatVec(vec) or tostring(fv)))
                        end
                    end
                    Log("首次捕获 HandleTerrainTool.toolHit 字段: " .. table.concat(fields, ", "),
                        "Captured HandleTerrainTool.toolHit")
                end

                -- 读取当前目标位置（优先 toolHit.ImpactPoint，回退 toolHit.Location、tool.HitLocation）
                local pos = nil
                local posSource = "none"
                if toolHit ~= nil then
                    pcall(function()
                        local ip = SafeReadVec(toolHit.ImpactPoint)
                        if ip and VecLen(ip) > 1.0 then
                            pos = ip
                            posSource = "toolHit.ImpactPoint"
                        end
                    end)
                    if not pos then
                        pcall(function()
                            local lo = SafeReadVec(toolHit.Location)
                            if lo and VecLen(lo) > 1.0 then
                                pos = lo
                                posSource = "toolHit.Location"
                            end
                        end)
                    end
                end
                if not pos and prevHitLoc and VecLen(prevHitLoc) > 1.0 then
                    pos = prevHitLoc
                    posSource = "tool.HitLocation"
                end

                -- 实时刷新瞄准点缓存，供 Home 精确锁高
                if pos and VecLen(pos) > 1.0 then
                    State.lastAimLocation = pos
                    State.lastAimClock = os.clock()
                end

                local started = (UnwrapParam(StartedParam) == true)
                local ended = (UnwrapParam(EndedParam) == true)
                local isUsing = (UnwrapParam(IsUsingParam) == true)
                local canUse = (UnwrapParam(CanUseParam) ~= false)

                if ended and not State.radiusLocked then
                    State.strokeRadius = nil
                    State.lastActiveDeformClock = 0
                    State.lastClientSubmitClock = 0
                end

                if not State.enabled or not pos or VecLen(pos) <= 1.0 then
                    return
                end

                -- 读取真实属性 Operation（仅整平类介入，其他操作 100% 原样放行）
                local opNum = nil
                pcall(function() opNum = SafeToNumber(tool.Operation) end)
                if opNum == nil or not FLATTEN_OPS[opNum] then
                    return
                end

                -- 标记本地玩家正在执行整平（辅助区分联机房主与队友）
                local now = os.clock()
                if isUsing or started then
                    State.localFlattenClock = now
                end

                -- 未锁高时：仅在空闲超时后重置 strokeRadius（避免单次拖动内频繁重置）
                if not State.radiusLocked and isUsing and (now - State.lastDeformClock) > STROKE_IDLE_RESET_SEC then
                    State.strokeRadius = nil
                    State.lastActiveDeformClock = 0
                    State.lastClientSubmitClock = 0
                end
                if isUsing or started then
                    State.lastDeformClock = now
                end

                -- 获取星球球心 C（优先 ASolarBody:GetCenter()）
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
                                "安全熔断: 当前半径 d=%.2fm 与目标 R=%.2fm 相差超过 100m，已拦截本次整平（请按 Home 重新锁高）",
                                d / 100.0, targetR / 100.0
                            ), "FUSE: delta > 100m, skipped")
                            WriteStatusFile("安全拦截：海拔相差超100m，请按 Home 重锁")
                        end
                        pcall(function()
                            if IsUsingParam and IsUsingParam.set then IsUsingParam:set(false) end
                        end)
                        return
                    end

                    local fieldsMap, fieldCount = InspectDeformationParamsStruct(false)
                    local gs = GetAstroGameState(controller)
                    local pawn = GetLocalPawn(controller)

                    -- 始终先屏蔽原版歪斜整平（即使在客机节流跳过帧中也绝不漏出一帧歪斜土块）
                    local okSuppress, errSuppress = pcall(function()
                        if IsUsingParam and IsUsingParam.set then
                            IsUsingParam:set(false)
                        else
                            error("IsUsingParam.set unavailable")
                        end
                    end)
                    if started then
                        pcall(function()
                            if StartedParam and StartedParam.set then
                                StartedParam:set(false)
                            end
                        end)
                    end

                    -- 判定权威端（房主 / 单人）vs 联机客机
                    local isAuthority = true
                    local okAuth, authVal = pcall(function()
                        if IsValidUObject(controller) and controller.HasAuthority then
                            return controller:HasAuthority()
                        elseif IsValidUObject(gs) and gs.HasAuthority then
                            return gs:HasAuthority()
                        end
                        return true
                    end)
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
                        if isNewStroke or accDt > 0.08 then
                            dt = (isNewStroke and accDt > 0.08) and 0.033 or 0.08
                        elseif accDt < 0.016 then
                            dt = 0.016
                        else
                            dt = accDt
                        end
                        State.lastClientSubmitClock = now
                        State.lastActiveDeformClock = now
                    end

                    local deformParams = BuildDeformParamsTable(
                        fieldsMap, fieldCount, tool, pawn, newPos, newNormal, opNum, dt
                    )
                    local scale = deformParams.Scale or 0
                    local intensity = deformParams.Intensity or 0
                    local hardness = deformParams.HardnessPenetration or 0

                    local okCall, errCall = false, "no_target"
                    local localOk, rpcOk = false, false
                    local callPath = "UNKNOWN"

                    -- 使用重入守卫包裹主动调用，防止自己 Hook 自己重复计算
                    State.inSelfDeformCall = true
                    State.sawServerRpcInThisCall = false
                    local okWrap, errWrap = pcall(function()
                        if isAuthority then
                            callPath = "HOST:DoDeformation"
                            if IsValidUObject(gs) then
                                okCall, errCall = pcall(function()
                                    gs:DoDeformation(deformParams, false)
                                end)
                                localOk = okCall
                            else
                                errCall = "no_gamestate"
                            end
                        else
                            -- 客机双通道：1) 先执行本地预测刷新客机视角体素 Mesh
                            if IsValidUObject(gs) then
                                local okL, errL = pcall(function()
                                    gs:DoDeformation(deformParams, false)
                                end)
                                localOk = okL
                                if not okL then
                                    errCall = "local:" .. tostring(errL)
                                end
                            else
                                errCall = "no_local_gamestate"
                            end

                            -- 2) 若 gs:DoDeformation 内部未顺带触发 ServerDoDeformation，再补发一次 RPC 同步给房主
                            if State.sawServerRpcInThisCall then
                                rpcOk = true
                                callPath = "CLIENT:LocalPredict(AutoRPC)"
                                okCall = localOk
                            else
                                callPath = "CLIENT:LocalPredict+ServerRPC"
                                if IsValidUObject(controller) and controller.ServerDoDeformation then
                                    local okR, errR = pcall(function()
                                        controller:ServerDoDeformation(deformParams)
                                    end)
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
                    end)
                    State.inSelfDeformCall = false
                    if not okWrap then
                        okCall = false
                        errCall = "wrap:" .. tostring(errWrap)
                    end

                    if State.activeDeformLogCount < 10 or not okCall then
                        if State.activeDeformLogCount < 10 then
                            State.activeDeformLogCount = State.activeDeformLogCount + 1
                        elseif State.activeDeformLogCount == 10 then
                            State.activeDeformLogCount = 11
                        else
                            return
                        end
                        local opName = DEFORM_TYPE_NAMES[opNum] or tostring(opNum)
                        Log(string.format(
                            "主动 %s #%d [%s] ok=%s(L:%s R:%s) err=%s suppress=%s(%s) | d=%.2f->R=%.2f dt=%.3f s=%.1f i=%.2f h=%d seq=%s | pos=%s n=%s | tool(%s/%s) hit(%s/%s)",
                            callPath, State.activeDeformLogCount, opName, tostring(okCall), tostring(localOk), tostring(rpcOk), tostring(errCall),
                            tostring(okSuppress), tostring(errSuppress),
                            d, targetR, dt, scale, intensity, hardness, tostring(deformParams.SequenceNumber),
                            FormatVec(newPos), FormatVec(newNormal),
                            tostring(okToolL), tostring(okToolN),
                            tostring(okHitIP), tostring(okHitIN)
                        ), string.format(
                            "%s #%d [%s] ok=%s(L:%s R:%s) dt=%.3f",
                            callPath, State.activeDeformLogCount, opName, tostring(okCall), tostring(localOk), tostring(rpcOk), dt
                        ))
                    end
                end
            end)
            if not ok then
                Log("HandleTerrainTool Hook 异常: " .. tostring(err),
                    "ERR HandleTerrainTool: " .. tostring(err))
            end
        end
    )

    -- 5. 辅助探测：/Script/Astro.DeformTool:ServerDoDeformTarget
    TryRegisterHook("ServerDoDeformTarget", "/Script/Astro.DeformTool:ServerDoDeformTarget",
        function(Context, TargetParam, HitNormalParam)
            pcall(function()
                if not State.dumpedTargetOnce then
                    State.dumpedTargetOnce = true
                    local t = UnwrapParam(TargetParam)
                    local n = UnwrapParam(HitNormalParam)
                    Log(string.format("首次捕获 ServerDoDeformTarget: arg1=%s arg2=%s",
                        tostring(t), tostring(n)),
                        "Captured ServerDoDeformTarget")
                end
            end)
        end
    )

    -- 6. 只读探针：/Script/Astro.AstroPlayerController:ClientDoDeformation（仅前 3 次记录字段与 Operation，不改写）
    TryRegisterHook("ClientDoDeformation", "/Script/Astro.AstroPlayerController:ClientDoDeformation",
        function(Context, ParamsParam)
            pcall(function()
                if State.dumpedClientDeformOnce >= 3 then return end
                State.dumpedClientDeformOnce = State.dumpedClientDeformOnce + 1
                local params = UnwrapParam(ParamsParam)
                if params == nil then return end
                local rawOp = nil
                pcall(function() rawOp = params.Operation end)
                local opNum = SafeToNumber(rawOp)
                Log(string.format("只读探针 ClientDoDeformation #%d | Operation=%s(%s)",
                    State.dumpedClientDeformOnce, tostring(opNum), tostring(DEFORM_TYPE_NAMES[opNum] or "?")),
                    string.format("Probe ClientDoDeformation #%d op=%s", State.dumpedClientDeformOnce, tostring(opNum)))
                if State.dumpedClientDeformOnce == 1 then
                    ProbeDeformParamsFields(params)
                end
            end)
        end
    )
end

-- ============================================================
-- 热键防抖与处理函数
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

local function ToggleEnabled()
    if not CheckKeyDebounce("INS") then return end
    ExecuteInGameThread(function()
        SetupHooks() -- 确保延迟加载场景下所有 Hook 已就绪
        State.enabled = not State.enabled
        if not State.radiusLocked then
            State.strokeRadius = nil
        end
        if State.enabled then
            State.deformLogCount = 0
            State.gsDeformLogCount = 0
            State.handleUsingLogCount = 0
            State.handleStartedLogCount = 0
            State.activeDeformLogCount = 0
            State.lastActiveDeformClock = 0
            State.lastClientSubmitClock = 0
            InspectDeformationParamsStruct(false)
            Log("连续球面整平已【开启】(Insert)", "Spherical Flatten: ON (Insert)")
            if State.radiusLocked and State.lockedRadius then
                WriteStatusFile(string.format("已开启球面整平（锁定海拔 R = %.2f m）", State.lockedRadius / 100.0))
            else
                WriteStatusFile("已开启球面整平（自动落笔海拔，按 Home 锁高）")
            end
        else
            Log("连续球面整平已【关闭】(Insert)，已恢复原版行为", "Spherical Flatten: OFF (Insert)")
            WriteStatusFile("已关闭球面整平，已恢复原版手感")
        end
    end)
end

local function ToggleRadiusLock()
    if not CheckKeyDebounce("HOME") then return end
    ExecuteInGameThread(function()
        SetupHooks()
        if State.radiusLocked then
            State.radiusLocked = false
            State.lockedRadius = nil
            State.lockedPlanetName = nil
            State.strokeRadius = nil
            Log("基准海拔锁定已【解除】(Home)，下次整平将自动取落笔点海拔",
                "Altitude Lock: UNLOCKED (Home)")
            WriteStatusFile("已解除基准海拔锁定（自动取落笔点海拔）")
            return
        end

        local pc = GetLocalPlayerController()
        local pos, src = SampleAimLocation(pc)
        if not pos then
            Log("锁高失败: 未能获取到地形工具瞄准点或玩家位置，请进入存档后重试",
                "Altitude Lock FAILED: no aim/pawn position")
            WriteStatusFile("锁高失败：未能获取瞄准点或玩家位置")
            return
        end

        local center, planetName = GetPlanetCenter(pos, pc)
        if not center then
            Log("锁高失败: 未能获取到当前所在星球 SolarBody 球心",
                "Altitude Lock FAILED: no SolarBody center")
            WriteStatusFile("锁高失败：未能获取当前星球球心")
            return
        end

        local r = VecDist(pos, center)
        if r < 1.0 then
            Log("锁高失败: 计算海拔半径异常 r=" .. tostring(r),
                "Altitude Lock FAILED: invalid radius")
            WriteStatusFile("锁高失败：计算海拔半径异常")
            return
        end

        State.radiusLocked = true
        State.lockedRadius = r
        State.lockedPlanetName = planetName
        State.strokeRadius = r
        Log(string.format(
            "基准海拔已【锁定】(Home) R = %.2f (cm) | 来源=%s | 采样点=%s | 星球=%s | 球心=%s",
            r, tostring(src), FormatVec(pos), tostring(planetName), FormatVec(center)
        ), string.format("Altitude Lock: LOCKED R = %.2f (%s)", r, tostring(src)))
        WriteStatusFile(string.format("已锁定基准海拔 R = %.2f m", r / 100.0))
    end)
end

local function TriggerReflectionDump()
    if not CheckKeyDebounce("PAGE_UP") then return end
    ExecuteInGameThread(function()
        SetupHooks()
        RunReflectionDump()
        WriteStatusFile("反射诊断已导出至 SphericalFlatten_dump.log")
    end)
end

-- ============================================================
-- 初始化入口
-- ============================================================
Log(string.format("%s v%s 已加载 | Insert=开关 Home=锁高 PageUp=反射导出 | 日志: %s",
    MOD_NAME, MOD_VERSION, LOG_PATH),
    string.format("Loaded v%s (Insert=Toggle, Home=LockRadius, PageUp=Dump)", MOD_VERSION))
WriteStatusFile("插件已加载（v" .. MOD_VERSION .. "），按 Insert 开启")

SetupHooks()

-- 注册热键（使用 Keybinds/Scripts/main.lua 定义的全局 Key 枚举）
pcall(RegisterKeyBind, Key.INS, ToggleEnabled)
pcall(RegisterKeyBind, Key.HOME, ToggleRadiusLock)
pcall(RegisterKeyBind, Key.PAGE_UP, TriggerReflectionDump)

-- 在 PlayerController / GameState 创建或重载时补一次 Hook，确保冷启动与切换存档稳定生效
pcall(NotifyOnNewObject, "/Script/Astro.AstroPlayerController", function()
    ExecuteInGameThread(function()
        SetupHooks()
    end)
end)
pcall(NotifyOnNewObject, "/Script/Astro.AstroGameState", function()
    ExecuteInGameThread(function()
        -- 回主菜单 / 加载新存档重建 GameState 时，彻底清空星球与海拔锁定缓存
        State.radiusLocked = false
        State.lockedRadius = nil
        State.lockedPlanetName = nil
        State.strokeRadius = nil
        State.lastPlanetCenter = nil
        State.lastPlanetName = nil
        State.lastAimLocation = nil
        State.lastClientSubmitClock = 0
        State.lastActiveDeformClock = 0
        State.inSelfDeformCall = false
        Log("检测到新 GameState，已重置星球缓存与海拔锁定状态",
            "New GameState -> reset planet & altitude lock")
        WriteStatusFile("新存档已就绪，已重置旧海拔锁定")
        SetupHooks()
    end)
end)
