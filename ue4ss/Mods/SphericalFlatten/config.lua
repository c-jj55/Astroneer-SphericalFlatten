-- SphericalFlatten 配置文件 / Configuration
-- 修改后保存，在游戏中按一次 Ctrl+R 热重载（需开启 EnableHotReloadSystem = 1）或重启游戏生效。
-- Save after editing, then press Ctrl+R once in-game (if EnableHotReloadSystem = 1) or restart.
--
-- 常用 UE4SS 键名参考 / Common UE4SS Key Names:
--   功能键 / Function : F1..F12 (注意避开原版已占用的 F6 / F7 | avoid vanilla F6 / F7)
--   导航键 / Nav      : INS, DEL, HOME, END, PAGE_UP, PAGE_DOWN
--   小键盘 / Numpad   : NUM_ZERO..NUM_NINE, NUM_LOCK, MULTIPLY, ADD, SUBTRACT, DECIMAL, DIVIDE
--   主键盘 / Main     : ZERO..NINE, A..Z, BACKSPACE, TAB, RETURN, CAPS_LOCK, SCROLL_LOCK
--   提示: 常见别名（如 Insert, Delete, PageUp, PageDown, Enter, 0..9）会自动识别。
--   Tip : Common aliases (Insert, Delete, PageUp, PageDown, Enter, 0..9) are auto-normalized.

return {
    -- 气泡提示语言 / Toast language: "auto" (follow game), "en" (English), "zh" (Chinese)
    language = "auto",

    -- 球面整平总开关（单键）/ Toggle spherical flattening (single key)
    toggleKey = "INS",

    -- 锁定/解锁基准海拔半径（单键）/ Lock or unlock target altitude radius (single key)
    lockRadiusKey = "HOME",

    -- 导出反射诊断日志（单键，设为 "" 可禁用）/ Dump reflection log (single key, "" to disable)
    dumpKey = "PAGE_UP",

    -- 球面整平时是否按原版消耗与收集土壤（true = 原版耗土/攒土，false = 免土壤模式）
    -- Use & collect soil like vanilla while flattening (true = vanilla soil, false = free soil)
    consumeSoil = true,

    -- 游戏内切换土壤模式的快捷键（默认 "" 不绑键防误触，需要时可填 "END" 等单键）
    -- Optional hotkey to toggle soil mode in-game ("" = disabled by default, e.g. "END")
    soilToggleKey = "",
}
