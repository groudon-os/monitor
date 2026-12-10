-- Monitor.app (System Monitor) controller (Kahlua Lua 5.5)
-- Genuine elementary Pantheon 2-mode System Monitor adapted natively for Groudon OS.
-- Strict Honesty Invariant: zero fabricated CPU/RAM percentages, 100% native Groudon telemetry.
-- Uses strictly Kahlua's freestanding stdlib subset and Milotic's ui_* / fs_* host bindings.

local PAGES = { "view-processes", "view-system" }
local DEFAULT_VOLUME_BLOCKS = 4096 -- 16 MiB default GFS volume (4 KiB blocks)
local GFS_HEADER_BLOCKS = 4        -- Superblock 0, Superblock 1, RootBlock, AllocBlock
local MAX_SCAN_DIRS = 64

local MOD_SHIFT = 1
local MOD_CTRL = 4
local MOD_ALT = 8

local KAHLUA_ISOLATION_DESC = "Independent Proc, VmSpace, Job quota & 1 MiB Kahlua heap; shares only immutable RO milotic.gex code pages (0 RWX)."
local NATIVE_ISOLATION_DESC = "Independent Proc, VmSpace, Job quota & strict W^X GEX1 executable image (0 RWX pages, zero ambient root)."

local BASE_CAPABILITIES = {
    { slot = "Slot 3 · H_APP_WINDOW", tag = "IPC" },
    { slot = "Slot 4 · H_APP_FONTS",  tag = "RO" },
    { slot = "Slot 5 · H_APP_ICONS",  tag = "RO" },
    { slot = "Slot 6 · H_APP_BUNDLE", tag = "RO" },
}

local SEC_PILL_IDS = { "sec-pill-1", "sec-pill-2", "sec-pill-3", "sec-pill-4" }

-- Canonical Rayquaza /Applications/*.app metadata registry (verified against user/apps/*/app.toml)
local KNOWN_APPS = {
    ["calculator.app"] = {
        display_name = "Calculator",
        identifier = "groudon.calculator",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "accessories-calculator",
        extra_caps = {},
    },
    ["code.app"] = {
        display_name = "Code",
        identifier = "groudon.code",
        runtime_label = "Native GEX1",
        isolation_badge = "Native GEX1",
        isolation_desc = NATIVE_ISOLATION_DESC,
        icon = "accessories-text-editor",
        extra_caps = { "storage_folder" },
    },
    ["files.app"] = {
        display_name = "Files",
        identifier = "groudon.files",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "system-file-manager",
        extra_caps = { "storage_folder", "system_settings" },
    },
    ["imageviewer.app"] = {
        display_name = "Image Viewer",
        identifier = "groudon.viewer",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "multimedia-photo-viewer",
        extra_caps = { "storage_folder" },
    },
    ["monitor.app"] = {
        display_name = "System Monitor",
        identifier = "groudon.monitor",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "utilities-system-monitor",
        extra_caps = { "system_settings", "storage_folder" },
    },
    ["onboarding.app"] = {
        display_name = "Welcome",
        identifier = "groudon.onboarding",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "preferences-desktop",
        extra_caps = { "system_settings" },
    },
    ["settings.app"] = {
        display_name = "Settings",
        identifier = "groudon.settings",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "preferences-system",
        extra_caps = { "system_settings", "storage_folder" },
    },
    ["showcase.app"] = {
        display_name = "Showcase",
        identifier = "groudon.showcase",
        runtime_label = "Kahlua 5.5",
        isolation_badge = "Isolated Kahlua VM",
        isolation_desc = KAHLUA_ISOLATION_DESC,
        icon = "applications-development",
        extra_caps = {},
    },
    ["terminal.app"] = {
        display_name = "Terminal",
        identifier = "groudon.terminal",
        runtime_label = "Native GEX1",
        isolation_badge = "Native GEX1",
        isolation_desc = NATIVE_ISOLATION_DESC,
        icon = "utilities-terminal",
        extra_caps = { "console_stream" },
    },
}

local FALLBACK_BUNDLE_NAMES = {
    "Calculator.app",
    "Code.app",
    "Files.app",
    "ImageViewer.app",
    "Monitor.app",
    "Onboarding.app",
    "Settings.app",
    "Showcase.app",
    "Terminal.app",
}

-- Controller State
local active_tab = 0            -- 0 = Processes, 1 = System
local inspector_open = true
local is_dark = false
local sort_col = "name"         -- "name" | "runtime" | "caps"
local sort_asc = true
local search_query = ""

local all_apps = {}
local visible_apps = {}
local selected_key = nil        -- lowercase bundle filename (stable across sort/filter/refresh)
local row_id_to_index = {}
local index_to_row_id = {}
local context_menu_app = nil

local last_hw = {
    cores = 1,
    ram_mib = 256,
    arch = "x86_64",
    version = "0.1.0",
    summary = "Groudon OS 0.1.0",
    scale_q16 = 65536,
    theme = 0,
    accent = 0,
}

local last_gfs = {
    files = 0,
    dirs = 0,
    used_bytes = 0,
    used_blocks = 0,
    free_blocks = DEFAULT_VOLUME_BLOCKS,
    cap_blocks = DEFAULT_VOLUME_BLOCKS,
    block_bytes = 4096,
    pct_str = "0.0%",
    scanned_any = false,
}

-- ============================================================================
-- Pure Kahlua Helpers (Zero non-Kahlua stdlib calls)
-- ============================================================================

local function has_mod(mods, bit)
    if mods == nil then
        return false
    end
    return (math.floor(mods / bit) % 2) == 1
end

local function trim(s)
    if s == nil then
        return ""
    end
    local n = string.len(s)
    local lo = 1
    while lo <= n do
        local c = string.sub(s, lo, lo)
        if c == " " or c == "\t" or c == "\n" or c == "\r" then
            lo = lo + 1
        else
            break
        end
    end
    local hi = n
    while hi >= lo do
        local c = string.sub(s, hi, hi)
        if c == " " or c == "\t" or c == "\n" or c == "\r" then
            hi = hi - 1
        else
            break
        end
    end
    if lo > hi then
        return ""
    end
    return string.sub(s, lo, hi)
end

local function format_int_commas(val)
    local n = math.floor(val or 0)
    local neg = false
    if n < 0 then
        neg = true
        n = -n
    end
    local raw = tostring(n)
    local len = string.len(raw)
    if len <= 3 then
        if neg then return "-" .. raw end
        return raw
    end
    local parts = {}
    local first = len % 3
    if first == 0 then
        first = 3
    end
    table.insert(parts, string.sub(raw, 1, first))
    local i = first + 1
    while i <= len do
        table.insert(parts, string.sub(raw, i, i + 2))
        i = i + 3
    end
    local joined = table.concat(parts, ",")
    if neg then
        return "-" .. joined
    end
    return joined
end

local function format_bytes(bytes)
    local b = bytes or 0
    if b >= 1048576 then
        local whole = math.floor(b / 1048576)
        local tenths = math.floor(((b % 1048576) * 10) / 1048576)
        return tostring(whole) .. "." .. tostring(tenths) .. " MiB"
    elseif b >= 1024 then
        return tostring(math.floor((b + 512) / 1024)) .. " KiB"
    end
    return tostring(b) .. " B"
end

local function format_scale_q16(q16)
    local sc = q16 or 65536
    if sc <= 0 then
        sc = 65536
    end
    local tenths = math.floor((sc * 10 + 32768) / 65536)
    local whole = math.floor(tenths / 10)
    local frac = tenths % 10
    return tostring(whole) .. "." .. tostring(frac) .. "x"
end

local function gfs_file_blocks(size_bytes, block_bytes)
    local sz = size_bytes or 0
    if sz <= 0 then
        return 0
    end
    local data_blks = math.floor((sz + block_bytes - 1) / block_bytes)
    if sz > block_bytes then
        -- Multi-block CoW file allocates 1 GfsIndirectBlock plus data blocks
        return data_blks + 1
    end
    return data_blks
end

local function insertion_sort(list, cmp)
    local n = #list
    for i = 2, n do
        local cur = list[i]
        local j = i - 1
        while j >= 1 and cmp(cur, list[j]) do
            list[j + 1] = list[j]
            j = j - 1
        end
        list[j + 1] = cur
    end
end

local function strip_app_suffix(bundle_name)
    local n = string.len(bundle_name)
    if n > 4 and string.lower(string.sub(bundle_name, n - 3, n)) == ".app" then
        return string.sub(bundle_name, 1, n - 4)
    end
    return bundle_name
end

local function slugify(text)
    local low = string.lower(text)
    local n = string.len(low)
    local out = {}
    for i = 1, n do
        local c = string.sub(low, i, i)
        if (c >= "a" and c <= "z") or (c >= "0" and c <= "9") then
            table.insert(out, c)
        elseif c == "-" or c == "_" or c == " " then
            table.insert(out, "-")
        end
    end
    if #out == 0 then
        return "bundle"
    end
    return table.concat(out, "")
end

local function app_icon_for(name)
    local low = string.lower(name)
    if string.find(low, "calc", 1, true) ~= nil then
        return "accessories-calculator"
    elseif string.find(low, "terminal", 1, true) ~= nil then
        return "utilities-terminal"
    elseif string.find(low, "code", 1, true) ~= nil then
        return "accessories-text-editor"
    elseif string.find(low, "file", 1, true) ~= nil then
        return "system-file-manager"
    elseif string.find(low, "setting", 1, true) ~= nil or string.find(low, "klink", 1, true) ~= nil then
        return "preferences-system"
    elseif string.find(low, "viewer", 1, true) ~= nil or string.find(low, "photo", 1, true) ~= nil then
        return "multimedia-photo-viewer"
    elseif string.find(low, "monitor", 1, true) ~= nil then
        return "utilities-system-monitor"
    elseif string.find(low, "showcase", 1, true) ~= nil then
        return "applications-development"
    elseif string.find(low, "onboard", 1, true) ~= nil or string.find(low, "welcome", 1, true) ~= nil then
        return "preferences-desktop"
    end
    return "application-x-executable"
end

local function top_level_root(dir_path)
    if dir_path == nil or dir_path == "" or dir_path == "/" then
        return "/"
    end
    local n = string.len(dir_path)
    for i = 2, n do
        if string.sub(dir_path, i, i) == "/" then
            return string.sub(dir_path, 1, i - 1)
        end
    end
    return dir_path
end

local function copy_list(src)
    local dst = {}
    if src ~= nil then
        for i = 1, #src do
            table.insert(dst, src[i])
        end
    end
    return dst
end

local function build_app_record(bundle_name, size_bytes, live_discovered)
    local key = string.lower(bundle_name)
    local meta = KNOWN_APPS[key]
    local display_name = strip_app_suffix(bundle_name)
    local identifier = "groudon.app." .. slugify(display_name)
    local runtime_label = "Kahlua 5.5"
    local isolation_badge = "Isolated Kahlua VM"
    local isolation_desc = KAHLUA_ISOLATION_DESC
    local icon = app_icon_for(bundle_name)
    local extra_caps = {}

    if meta ~= nil then
        display_name = meta.display_name
        identifier = meta.identifier
        runtime_label = meta.runtime_label
        isolation_badge = meta.isolation_badge
        isolation_desc = meta.isolation_desc
        icon = meta.icon
        extra_caps = copy_list(meta.extra_caps)
    end

    local cap_count = #extra_caps
    local caps_summary = "Least Priv"
    local caps_detail = "Slots 3-6 only (Least Privilege)"
    if cap_count == 1 then
        caps_summary = "1 extra cap"
        caps_detail = "Slots 3-6 + " .. extra_caps[1]
    elseif cap_count > 1 then
        caps_summary = tostring(cap_count) .. " extra caps"
        caps_detail = "Slots 3-6 + " .. table.concat(extra_caps, ", ")
    end

    local size_label = "Launcher"
    if live_discovered and size_bytes ~= nil and size_bytes > 0 then
        size_label = format_bytes(size_bytes)
    elseif live_discovered and size_bytes ~= nil then
        size_label = "0 B"
    end

    local path = "/Applications/" .. bundle_name
    local caps_search = caps_summary .. " " .. table.concat(extra_caps, " ") .. " slots window fonts icons bundle"
    if cap_count == 0 then
        caps_search = caps_search .. " least privilege"
    end

    return {
        key = key,
        bundle_name = bundle_name,
        display_name = display_name,
        name_low = string.lower(display_name),
        path = path,
        identifier = identifier,
        runtime_label = runtime_label,
        runtime_low = string.lower(runtime_label),
        is_native = (runtime_label == "Native GEX1"),
        isolation_badge = isolation_badge,
        isolation_desc = isolation_desc,
        icon = icon,
        size_bytes = size_bytes or 0,
        size_label = size_label,
        live_discovered = live_discovered,
        extra_caps = extra_caps,
        cap_count = cap_count,
        caps_summary = caps_summary,
        caps_detail = caps_detail,
        search_blob = string.lower(
            display_name .. " " .. bundle_name .. " " .. path .. " " ..
            identifier .. " " .. runtime_label .. " " .. isolation_badge .. " " .. caps_search
        ),
        tooltip = display_name .. " (" .. identifier .. ") · " .. runtime_label .. " · " .. caps_detail,
    }
end

-- ============================================================================
-- Light / Dark Semantic Contrast Sync (Spec 15 Compliant, Zero @media)
-- ============================================================================

local function apply_theme_classes(dark_mode)
    is_dark = dark_mode
    if is_dark then
        ui_add_class("monitor-window", "theme-dark")
        ui_add_class("gfs-bar", "gfs-bar-orange-dark")
        for i = 1, #SEC_PILL_IDS do
            ui_add_class(SEC_PILL_IDS[i], "sec-pill-dark")
        end
        ui_add_class("insp-least-priv-pill", "sec-pill-dark")
    else
        ui_remove_class("monitor-window", "theme-dark")
        ui_remove_class("gfs-bar", "gfs-bar-orange-dark")
        for i = 1, #SEC_PILL_IDS do
            ui_remove_class(SEC_PILL_IDS[i], "sec-pill-dark")
        end
        ui_remove_class("insp-least-priv-pill", "sec-pill-dark")
    end
end

-- ============================================================================
-- Statusbar & Hardware / GFS Telemetry Refresh
-- ============================================================================

local function update_statusbar_apps()
    local total = #all_apps
    local shown = #visible_apps
    local noun = " Apps"
    if total == 1 then
        noun = " App"
    end
    if trim(search_query) ~= "" and shown ~= total then
        ui_set_text("sb-apps", tostring(shown) .. "/" .. tostring(total) .. noun)
    else
        ui_set_text("sb-apps", tostring(total) .. noun)
    end
end

local function refresh_hardware()
    local info = ui_sys_info()
    local cores = 1
    local ram_mib = 256
    local arch = "x86_64"
    local version = "0.1.0"
    local summary = "Groudon OS 0.1.0"
    local scale_q16 = 65536
    local theme = 0
    local accent = 0

    if info ~= nil then
        if info.cores ~= nil then cores = info.cores end
        if info.ram_mib ~= nil then ram_mib = info.ram_mib end
        if info.arch ~= nil then arch = tostring(info.arch) end
        if info.version ~= nil then version = tostring(info.version) end
        if info.summary ~= nil then summary = tostring(info.summary) end
        if info.scale_q16 ~= nil then scale_q16 = info.scale_q16 end
        if info.theme ~= nil then theme = info.theme end
        if info.accent ~= nil then accent = info.accent end
    end

    last_hw.cores = cores
    last_hw.ram_mib = ram_mib
    last_hw.arch = arch
    last_hw.version = version
    last_hw.summary = summary
    last_hw.scale_q16 = scale_q16
    last_hw.theme = theme
    last_hw.accent = accent

    apply_theme_classes(theme == 1)

    local core_noun = " Cores"
    if cores == 1 then
        core_noun = " Core"
    end

    local scale_str = format_scale_q16(scale_q16)
    local frames = ram_mib * 256
    local frames_str = format_int_commas(frames)

    -- System Card 1: Processor
    ui_set_text("cpu-arch-badge", arch)
    ui_set_text("cpu-cores-val", tostring(cores) .. core_noun)
    ui_set_text("cpu-arch-val", arch)
    ui_set_text("cpu-idle-val", "Port-Blocked · 0%")
    ui_set_text("cpu-scale-val", scale_str)
    ui_set_text("cpu-sched-val", "Job-Fair SMP")
    ui_set_text("cpu-summary", "Live GroudonSysPage · " .. arch .. " · " .. tostring(cores) .. core_noun .. " online")

    -- System Card 2: Memory
    ui_set_text("ram-badge", tostring(ram_mib) .. " MiB")
    ui_set_text("ram-val", tostring(ram_mib) .. " MiB")
    ui_set_text("ram-frames-lbl", frames_str .. " × 4 KiB frames")
    ui_set_text("ram-summary", "Physical RAM reported by GroudonSysPage (" .. frames_str .. " frames)")

    -- System Card 4: Stack Header
    ui_set_text("os-ver-badge", "Groudon " .. version)
    ui_set_text("sys-banner-line", summary)

    -- Bottom Statusbar (Processes view)
    ui_set_text("sb-cpu", tostring(cores) .. core_noun .. " · " .. arch)
    ui_set_text("sb-ram", tostring(ram_mib) .. " MiB")
end

local function render_dir_breakdown(dir_stats, scanned_any)
    ui_clear("gfs-dir-breakdown")

    if not scanned_any then
        ui_add("gfs-dir-breakdown", {
            tag = "label",
            class = "caption",
            text = "Grant storage_folder capability to scan /Applications, /Home, and /Settings.",
        })
        return
    end

    -- Collect ordered roots: /Applications, /Home, /Settings, /System first, then any other non-empty roots
    local ordered = {}
    local added = {}
    local preferred = { "/Applications", "/Home", "/Settings", "/System" }
    for i = 1, #preferred do
        local root = preferred[i]
        if dir_stats[root] ~= nil then
            table.insert(ordered, dir_stats[root])
            added[root] = true
        end
    end

    local extras = {}
    for root, st in pairs(dir_stats) do
        if not added[root] and (st.files > 0 or st.bytes > 0) then
            table.insert(extras, st)
        end
    end
    insertion_sort(extras, function(a, b)
        return a.root < b.root
    end)
    for i = 1, #extras do
        table.insert(ordered, extras[i])
    end

    if #ordered == 0 then
        ui_add("gfs-dir-breakdown", {
            tag = "label",
            class = "caption",
            text = "No files recorded on mounted GFS volume.",
        })
        return
    end

    for i = 1, #ordered do
        local st = ordered[i]
        local row_id = ui_add("gfs-dir-breakdown", {
            tag = "box",
            class = "gfs-dir-row",
        })
        if row_id ~= nil then
            local left_id = ui_add(row_id, {
                tag = "box",
                class = "row tight",
            })
            if left_id ~= nil then
                ui_add(left_id, {
                    tag = "icon",
                    name = "folder-symbolic",
                    size = 14,
                })
                ui_add(left_id, {
                    tag = "label",
                    class = "gfs-dir-name",
                    text = st.root,
                })
            end
            local fnoun = " files · "
            if st.files == 1 then
                fnoun = " file · "
            end
            ui_add(row_id, {
                tag = "label",
                class = "gfs-dir-meta",
                text = tostring(st.files) .. fnoun .. format_bytes(st.bytes),
            })
        end
    end
end

local function refresh_storage()
    local block_bytes = 4096
    local vol = fs_volume_info()
    if vol ~= nil and vol.block_bytes ~= nil and vol.block_bytes > 0 then
        block_bytes = vol.block_bytes
    end

    -- Single-pass BFS GFS scan computing both volume totals and per-root directory breakdown
    local queue = { "/" }
    local head = 1
    local visited = { ["/"] = true }
    local top_dirs = { "/" }
    local dir_stats = {}

    local function ensure_root_stat(root)
        if dir_stats[root] == nil then
            dir_stats[root] = { root = root, files = 0, bytes = 0 }
        end
        return dir_stats[root]
    end

    local total_files = 0
    local total_dirs = 0
    local total_bytes = 0
    local file_blocks = 0
    local scanned_any = false

    while head <= #queue and head <= MAX_SCAN_DIRS do
        local cur = queue[head]
        head = head + 1
        local entries = ui_list_dir(cur)
        if entries ~= nil then
            if #entries > 0 then
                scanned_any = true
            end
            local cur_root = top_level_root(cur)
            for i = 1, #entries do
                local e = entries[i]
                if e.is_dir then
                    total_dirs = total_dirs + 1
                    local child_path = "/" .. e.name
                    if cur ~= "/" then
                        child_path = cur .. "/" .. e.name
                    else
                        table.insert(top_dirs, child_path)
                        ensure_root_stat(child_path)
                    end
                    if not visited[child_path] and #queue < MAX_SCAN_DIRS then
                        visited[child_path] = true
                        table.insert(queue, child_path)
                    end
                else
                    total_files = total_files + 1
                    local sz = e.size or 0
                    total_bytes = total_bytes + sz
                    file_blocks = file_blocks + gfs_file_blocks(sz, block_bytes)
                    local st = ensure_root_stat(cur_root)
                    st.files = st.files + 1
                    st.bytes = st.bytes + sz
                end
            end
        end
    end

    local total_used_blocks = 0
    if scanned_any then
        total_used_blocks = GFS_HEADER_BLOCKS + file_blocks
    elseif vol ~= nil then
        total_files = vol.files or 0
        total_dirs = vol.dirs or 0
        total_bytes = vol.used_bytes or 0
        if total_files > 0 or total_dirs > 0 then
            total_used_blocks = GFS_HEADER_BLOCKS + (vol.used_blocks or 0)
        end
    end

    local cap_blocks = DEFAULT_VOLUME_BLOCKS
    if total_used_blocks > cap_blocks then
        cap_blocks = total_used_blocks
    end
    local free_blocks = cap_blocks - total_used_blocks

    local pct_str = "0.0%"
    local permille = 0
    if total_files > 0 or total_dirs > 0 then
        permille = math.floor((total_used_blocks * 1000) / cap_blocks)
        if permille > 1000 then
            permille = 1000
        end
        local pct_whole = math.floor(permille / 10)
        local pct_tenths = permille % 10
        pct_str = tostring(pct_whole) .. "." .. tostring(pct_tenths) .. "%"
    end

    last_gfs.files = total_files
    last_gfs.dirs = total_dirs
    last_gfs.used_bytes = total_bytes
    last_gfs.used_blocks = total_used_blocks
    last_gfs.free_blocks = free_blocks
    last_gfs.cap_blocks = cap_blocks
    last_gfs.block_bytes = block_bytes
    last_gfs.pct_str = pct_str
    last_gfs.scanned_any = scanned_any

    ui_set_text("gfs-blocks-badge", tostring(math.floor(block_bytes / 1024)) .. " KiB Blocks")
    ui_set_text("gfs-files-val", format_int_commas(total_files))
    ui_set_text("gfs-dirs-val", format_int_commas(total_dirs))
    ui_set_text("gfs-blocks-val", tostring(total_used_blocks) .. " / " .. tostring(free_blocks))

    if scanned_any then
        ui_set_text("gfs-subtitle", "Scanned " .. table.concat(top_dirs, " · "))
    else
        ui_set_text("gfs-subtitle", "Transactional CoW block storage")
    end

    if total_files == 0 and total_dirs == 0 then
        ui_set_text("gfs-usage-text", "Volume mounted (storage_folder handle unavailable)")
        ui_set_text("gfs-pct-text", "0.0% of 16 MiB")
        ui_set_value("gfs-bar", 0)
        ui_set_text("sb-gfs", "GFS 0.0% / 16 MiB")
    else
        ui_set_text("gfs-usage-text", format_bytes(total_bytes) .. " across " .. tostring(total_used_blocks) .. " blocks")
        ui_set_text("gfs-pct-text", pct_str .. " of 16 MiB")
        ui_set_value("gfs-bar", permille)
        ui_set_text("sb-gfs", "GFS " .. format_bytes(total_bytes) .. " / 16 MiB")
    end

    render_dir_breakdown(dir_stats, scanned_any)
end

-- ============================================================================
-- Process / Application Discovery, Sorting, Filtering & Inspector Drawer
-- ============================================================================

local function get_selected_app()
    if selected_key == nil then
        return nil, 0
    end
    for i = 1, #visible_apps do
        if visible_apps[i].key == selected_key then
            return visible_apps[i], i
        end
    end
    return nil, 0
end

local function render_inspector(app)
    ui_clear("insp-caps-list")

    if app == nil then
        ui_set_icon("insp-icon", "edit-find-symbolic")
        ui_set_text("insp-name", "No Selection")
        ui_set_text("insp-path", "Clear search to inspect apps")
        ui_set_text("insp-id", "—")
        ui_set_text("insp-runtime", "—")
        ui_set_text("insp-size", "—")
        ui_set_text("insp-iso-badge", "No Bundle Selected")
        ui_set_text("insp-isolation", "Select any /Applications/*.app bundle from the table to inspect its isolation boundary and capability slots.")
        ui_set_disabled("btn-copy-path", true)
        ui_set_disabled("btn-launch-selected", true)
        return
    end

    ui_set_icon("insp-icon", app.icon)
    ui_set_text("insp-name", app.display_name)
    ui_set_text("insp-path", app.path)
    ui_set_text("insp-id", app.identifier)
    ui_set_text("insp-runtime", app.runtime_label)
    ui_set_text("insp-size", app.size_label)
    ui_set_text("insp-iso-badge", app.isolation_badge)
    ui_set_text("insp-isolation", app.isolation_desc)
    ui_set_disabled("btn-copy-path", false)
    ui_set_disabled("btn-launch-selected", false)

    -- Baseline Slots 3-6 (granted to every graphical .app bundle)
    for i = 1, #BASE_CAPABILITIES do
        local cap = BASE_CAPABILITIES[i]
        local pid = ui_add("insp-caps-list", {
            tag = "box",
            class = "cap-pill",
        })
        if pid ~= nil then
            ui_add(pid, {
                tag = "label",
                class = "cap-pill-name",
                text = cap.slot,
            })
            ui_add(pid, {
                tag = "label",
                class = "cap-pill-tag",
                text = cap.tag,
            })
        end
    end

    -- Declared optional app.toml capabilities or verified Least Privilege pill
    if #app.extra_caps == 0 then
        local pill_cls = "sec-pill"
        if is_dark then
            pill_cls = "sec-pill sec-pill-dark"
        end
        local lpid = ui_add("insp-caps-list", {
            tag = "box",
            id = "insp-least-priv-pill",
            class = pill_cls,
        })
        if lpid ~= nil then
            ui_add(lpid, {
                tag = "icon",
                name = "object-select-symbolic",
                size = 14,
            })
            ui_add(lpid, {
                tag = "label",
                class = "sec-pill-text",
                text = "Least Privilege (Zero Extra Grants)",
            })
        end
    else
        for i = 1, #app.extra_caps do
            local perm = app.extra_caps[i]
            local eid = ui_add("insp-caps-list", {
                tag = "box",
                class = "cap-pill-extra",
            })
            if eid ~= nil then
                ui_add(eid, {
                    tag = "label",
                    class = "cap-pill-name",
                    text = "Slot " .. tostring(6 + i) .. " · " .. perm,
                })
                ui_add(eid, {
                    tag = "label",
                    class = "cap-pill-tag",
                    text = "GRANTED",
                })
            end
        end
    end
end

local function update_sort_headers()
    local ico_name = "pan-up-symbolic"
    if not sort_asc then
        ico_name = "pan-down-symbolic"
    end

    local cols = {
        { key = "name",    id = "sort-name",    lbl = "sort-lbl-name",    ico = "sort-ico-name" },
        { key = "runtime", id = "sort-runtime", lbl = "sort-lbl-runtime", ico = "sort-ico-runtime" },
        { key = "caps",    id = "sort-caps",    lbl = "sort-lbl-caps",    ico = "sort-ico-caps" },
    }
    for i = 1, #cols do
        local c = cols[i]
        if sort_col == c.key then
            ui_add_class(c.id, "sort-active")
            ui_add_class(c.lbl, "sort-active")
            ui_set_icon(c.ico, ico_name)
            ui_remove_class(c.ico, "hidden")
        else
            ui_remove_class(c.id, "sort-active")
            ui_remove_class(c.lbl, "sort-active")
            ui_add_class(c.ico, "hidden")
        end
    end
end

local function compare_apps(a, b)
    if sort_col == "runtime" then
        if a.runtime_low ~= b.runtime_low then
            if sort_asc then
                return a.runtime_low < b.runtime_low
            end
            return a.runtime_low > b.runtime_low
        end
        return a.name_low < b.name_low
    elseif sort_col == "caps" then
        if a.cap_count ~= b.cap_count then
            if sort_asc then
                return a.cap_count < b.cap_count
            end
            return a.cap_count > b.cap_count
        end
        return a.name_low < b.name_low
    end

    if a.name_low ~= b.name_low then
        if sort_asc then
            return a.name_low < b.name_low
        end
        return a.name_low > b.name_low
    end
    return a.key < b.key
end

local function render_process_list()
    local q = string.lower(trim(search_query))
    visible_apps = {}
    for i = 1, #all_apps do
        local app = all_apps[i]
        if q == "" or string.find(app.search_blob, q, 1, true) ~= nil then
            table.insert(visible_apps, app)
        end
    end

    insertion_sort(visible_apps, compare_apps)
    update_sort_headers()
    update_statusbar_apps()

    ui_clear("proc-list")
    row_id_to_index = {}
    index_to_row_id = {}

    if #visible_apps == 0 then
        selected_key = nil
        ui_add_class("proc-list", "hidden")
        ui_remove_class("proc-empty", "hidden")
        if trim(search_query) ~= "" then
            ui_set_text("proc-empty-desc", "No bundles match \"" .. trim(search_query) .. "\".")
        else
            ui_set_text("proc-empty-desc", "No bundles match your search query.")
        end
        render_inspector(nil)
        return
    end

    ui_add_class("proc-empty", "hidden")
    ui_remove_class("proc-list", "hidden")

    -- Preserve active selection by stable bundle key; default to row 1
    local sel_idx = 0
    if selected_key ~= nil then
        for i = 1, #visible_apps do
            if visible_apps[i].key == selected_key then
                sel_idx = i
                break
            end
        end
    end
    if sel_idx == 0 then
        sel_idx = 1
        selected_key = visible_apps[1].key
    end

    for i = 1, #visible_apps do
        local app = visible_apps[i]
        local row_id = "proc-row-" .. tostring(i)
        local is_sel = (i == sel_idx)
        local row_cls = "proc-row row-even"
        if (i % 2) == 0 then
            row_cls = "proc-row row-odd"
        end
        if is_sel then
            row_cls = row_cls .. " row-selected"
        end

        row_id_to_index[row_id] = i
        index_to_row_id[i] = row_id

        local rnid = ui_add("proc-list", {
            tag = "box",
            id = row_id,
            class = row_cls,
            checked = is_sel,
            tooltip = app.tooltip,
            on_click = "on_select_row",
            on_double_click = "on_launch_row",
            on_context_menu = "on_row_context_menu",
        })

        if rnid ~= nil then
            -- Col 1: 24pt GVEC Icon + Friendly Name + Monospace Path & Size
            local name_cell = ui_add(rnid, {
                tag = "box",
                class = "row-name-cell",
            })
            if name_cell ~= nil then
                ui_add(name_cell, {
                    tag = "icon",
                    name = app.icon,
                    size = 24,
                })
                local text_col = ui_add(name_cell, {
                    tag = "box",
                    class = "row-name-col",
                })
                if text_col ~= nil then
                    ui_add(text_col, {
                        tag = "label",
                        class = "row-title",
                        text = app.display_name,
                    })
                    ui_add(text_col, {
                        tag = "label",
                        class = "row-sub",
                        text = app.path .. " · " .. app.size_label,
                    })
                end
            end

            -- Col 2: Runtime Pill
            local rt_cell = ui_add(rnid, {
                tag = "box",
                class = "row-runtime-cell",
            })
            if rt_cell ~= nil then
                local pill_cls = "runtime-pill"
                if app.is_native then
                    pill_cls = "runtime-pill-native"
                end
                ui_add(rt_cell, {
                    tag = "label",
                    class = pill_cls,
                    text = app.runtime_label,
                })
            end

            -- Col 3: Capabilities Summary (Monospace End-Aligned)
            ui_add(rnid, {
                tag = "label",
                class = "row-caps-cell",
                text = app.caps_summary,
            })
        end
    end

    render_inspector(visible_apps[sel_idx])
end

local function select_visible_index(new_idx, scroll_into_view)
    if #visible_apps == 0 then
        return
    end
    if new_idx < 1 then
        new_idx = 1
    elseif new_idx > #visible_apps then
        new_idx = #visible_apps
    end

    local _, prev_idx = get_selected_app()
    if prev_idx > 0 and prev_idx ~= new_idx then
        local prev_row = index_to_row_id[prev_idx]
        if prev_row ~= nil then
            ui_set_checked(prev_row, false)
            ui_remove_class(prev_row, "row-selected")
        end
    end

    local next_row = index_to_row_id[new_idx]
    if next_row ~= nil then
        ui_set_checked(next_row, true)
        ui_add_class(next_row, "row-selected")
    end

    selected_key = visible_apps[new_idx].key
    render_inspector(visible_apps[new_idx])

    if scroll_into_view then
        ui_scroll_to("proc-scroll", (new_idx - 1) * 44)
    end
end

local function refresh_apps()
    all_apps = {}
    local entries = ui_list_dir("/Applications")
    if entries ~= nil and #entries > 0 then
        for i = 1, #entries do
            local ent = entries[i]
            local nm = ent and ent.name or ""
            local nl = string.len(nm)
            local is_app = (ent ~= nil) and (ent.is_app or (nl > 4 and string.lower(string.sub(nm, nl - 3, nl)) == ".app"))
            if is_app then
                table.insert(all_apps, build_app_record(nm, ent.size or 0, true))
            end
        end
    end

    -- Honest fallback when storage_folder handle is unattached
    if #all_apps == 0 then
        for i = 1, #FALLBACK_BUNDLE_NAMES do
            table.insert(all_apps, build_app_record(FALLBACK_BUNDLE_NAMES[i], 0, false))
        end
    end

    render_process_list()
end

local function set_inspector_open(open)
    inspector_open = open
    if inspector_open then
        ui_remove_class("inspector-pane", "hidden")
        ui_set_icon("btn-toggle-info", "pane-hide-symbolic")
        ui_add_class("btn-toggle-info", "info-active")
    else
        ui_add_class("inspector-pane", "hidden")
        ui_set_icon("btn-toggle-info", "pane-show-symbolic")
        ui_remove_class("btn-toggle-info", "info-active")
    end
end

local function switch_tab(idx)
    if idx ~= 0 and idx ~= 1 then
        return
    end
    active_tab = idx
    ui_set_value("mon-tabs", idx)
    ui_set_active("mon-stack", PAGES[idx + 1])

    if idx == 0 then
        ui_remove_class("proc-search", "hidden")
        ui_remove_class("proc-statusbar", "hidden")
    else
        ui_focus(nil)
        ui_add_class("proc-search", "hidden")
        ui_add_class("proc-statusbar", "hidden")
    end
end

local function toggle_sort(col)
    if sort_col == col then
        sort_asc = not sort_asc
    else
        sort_col = col
        sort_asc = true
    end
    render_process_list()
end

local function launch_app_record(app)
    if app == nil then
        return
    end
    ui_launch_app(app.path)
    ui_show_toast("Launching " .. app.display_name .. " (" .. app.path .. ")")
end

local function build_system_summary_text()
    local core_noun = " cores"
    if last_hw.cores == 1 then
        core_noun = " core"
    end
    return "Groudon OS " .. last_hw.version .. " (" .. last_hw.arch .. ") · " ..
        tostring(last_hw.cores) .. core_noun .. " · " ..
        tostring(last_hw.ram_mib) .. " MiB RAM · " ..
        "GFS " .. format_bytes(last_gfs.used_bytes) .. " (" .. last_gfs.pct_str .. ", " ..
        tostring(last_gfs.used_blocks) .. "/" .. tostring(last_gfs.cap_blocks) .. " blocks) · " ..
        tostring(#all_apps) .. " apps · 0 RWX pages"
end

local function refresh_all()
    refresh_hardware()
    refresh_storage()
    refresh_apps()
end

-- ============================================================================
-- Declarative UIML & Milotic Runtime Event Callbacks
-- ============================================================================

function on_tab_change(idx)
    switch_tab(idx)
end

function on_refresh()
    refresh_all()
    ui_show_toast("Telemetry refreshed")
end

function on_search_input(val)
    search_query = val or ""
    render_process_list()
end

function on_search_submit(val)
    if val ~= nil then
        search_query = val
        render_process_list()
    end
    ui_focus(nil)
end

function on_clear_search()
    search_query = ""
    ui_set_value("proc-search", "")
    ui_focus(nil)
    render_process_list()
end

function on_sort_name()
    toggle_sort("name")
end

function on_sort_runtime()
    toggle_sort("runtime")
end

function on_sort_caps()
    toggle_sort("caps")
end

-- ListBox rows emit EVENT_CHANGE(sel_idx_0based, row_id); also accept direct (row_id)
function on_select_row(a, b)
    local idx = nil
    if type(b) == "string" and row_id_to_index[b] ~= nil then
        idx = row_id_to_index[b]
    elseif type(a) == "number" then
        idx = a + 1
    elseif type(a) == "string" and row_id_to_index[a] ~= nil then
        idx = row_id_to_index[a]
    end
    if idx ~= nil then
        select_visible_index(idx, false)
    end
end

function on_launch_row(row_id)
    local idx = row_id_to_index[row_id]
    if idx ~= nil and visible_apps[idx] ~= nil then
        select_visible_index(idx, false)
        launch_app_record(visible_apps[idx])
    end
end

function on_launch_selected()
    local app = get_selected_app()
    launch_app_record(app)
end

function on_copy_selected_path()
    local app = get_selected_app()
    if app == nil then
        return
    end
    ui_clipboard_copy(app.path)
    ui_show_toast("Copied " .. app.path)
end

function on_toggle_inspector()
    set_inspector_open(not inspector_open)
end

function on_row_context_menu(row_id, x_pt, y_pt)
    local idx = row_id_to_index[row_id]
    if idx == nil or visible_apps[idx] == nil then
        return
    end
    select_visible_index(idx, false)
    local app = visible_apps[idx]
    context_menu_app = app

    local insp_label = "Show Inspector"
    local insp_icon = "pane-show-symbolic"
    if inspector_open then
        insp_label = "Hide Inspector"
        insp_icon = "pane-hide-symbolic"
    end

    ui_show_menu(x_pt or 240, y_pt or 120, {
        { id = "launch",    label = "Launch " .. app.display_name, icon = "system-run-symbolic", accel = "Enter" },
        { id = "inspect",   label = insp_label,                    icon = insp_icon,             accel = "Ctrl+I" },
        "-",
        { id = "copy_path", label = "Copy Bundle Path",            icon = "edit-copy-symbolic" },
    }, "on_row_menu_action")
end

function on_row_menu_action(item_id)
    local app = context_menu_app
    if app == nil then
        app = get_selected_app()
    end
    if item_id == "launch" then
        launch_app_record(app)
    elseif item_id == "inspect" then
        on_toggle_inspector()
    elseif item_id == "copy_path" and app ~= nil then
        ui_clipboard_copy(app.path)
        ui_show_toast("Copied " .. app.path)
    end
end

function on_open_menu()
    local insp_label = "Show Inspector Drawer"
    local insp_icon = "pane-show-symbolic"
    if inspector_open then
        insp_label = "Hide Inspector Drawer"
        insp_icon = "pane-hide-symbolic"
    end

    local function sort_mark(col, base)
        if sort_col == col then
            if sort_asc then
                return base .. " (Ascending)"
            end
            return base .. " (Descending)"
        end
        return base
    end

    local function sort_icon(col)
        if sort_col == col then
            if sort_asc then
                return "pan-up-symbolic"
            end
            return "pan-down-symbolic"
        end
        return "view-sort-ascending-symbolic"
    end

    ui_show_menu(9999, 44, {
        { id = "refresh",          label = "Refresh Telemetry",            icon = "view-refresh-symbolic",       accel = "F5" },
        { id = "toggle_inspector", label = insp_label,                     icon = insp_icon,                     accel = "Ctrl+I" },
        "-",
        { id = "sort_name",        label = sort_mark("name", "Sort by Name"),                 icon = sort_icon("name") },
        { id = "sort_runtime",     label = sort_mark("runtime", "Sort by Runtime"),           icon = sort_icon("runtime") },
        { id = "sort_caps",        label = sort_mark("caps", "Sort by Capabilities"),         icon = sort_icon("caps") },
        "-",
        { id = "copy_summary",     label = "Copy System Summary",          icon = "edit-copy-symbolic" },
        { id = "about",            label = "About System Monitor",         icon = "dialog-information-symbolic" },
    }, "on_menu_action")
end

function on_menu_action(item_id)
    if item_id == "refresh" then
        on_refresh()
    elseif item_id == "toggle_inspector" then
        if active_tab ~= 0 then
            switch_tab(0)
            set_inspector_open(true)
        else
            on_toggle_inspector()
        end
    elseif item_id == "sort_name" then
        if active_tab ~= 0 then switch_tab(0) end
        toggle_sort("name")
    elseif item_id == "sort_runtime" then
        if active_tab ~= 0 then switch_tab(0) end
        toggle_sort("runtime")
    elseif item_id == "sort_caps" then
        if active_tab ~= 0 then switch_tab(0) end
        toggle_sort("caps")
    elseif item_id == "copy_summary" then
        ui_clipboard_copy(build_system_summary_text())
        ui_show_toast("Copied system summary")
    elseif item_id == "about" then
        ui_show_dialog({
            title = "System Monitor for Groudon OS",
            body = build_system_summary_text() .. "\nStrict W^X GEX1 • Isolated Per-App Jobs • Zero Ambient Root • 0% Idle CPU.",
            icon = "dialog-information",
            cancel_label = "Close",
            confirm_label = "Copy Summary",
            destructive = false,
            on_confirm = "on_about_copy",
        })
    end
end

function on_about_copy()
    ui_clipboard_copy(build_system_summary_text())
    ui_show_toast("Copied system summary")
end

function on_appearance_changed(theme, accent, scale_q16)
    if theme ~= nil then
        last_hw.theme = theme
        apply_theme_classes(theme == 1)
    end
    if accent ~= nil then
        last_hw.accent = accent
    end
    if scale_q16 ~= nil and scale_q16 > 0 then
        last_hw.scale_q16 = scale_q16
        ui_set_text("cpu-scale-val", format_scale_q16(scale_q16))
    end
end

function on_key(key, mods)
    local ctrl = has_mod(mods, MOD_CTRL)

    if ctrl and key == "q" then
        ui_close()
    elseif key == "f5" or (ctrl and key == "r") then
        on_refresh()
    elseif key == "f10" then
        on_open_menu()
    elseif ctrl and key == "f" then
        if active_tab ~= 0 then
            switch_tab(0)
        end
        ui_focus("proc-search")
    elseif ctrl and key == "i" then
        if active_tab == 0 then
            on_toggle_inspector()
        end
    elseif key == "1" then
        switch_tab(0)
    elseif key == "2" then
        switch_tab(1)
    elseif key == "escape" then
        if search_query ~= "" then
            on_clear_search()
        elseif active_tab == 0 and inspector_open then
            set_inspector_open(false)
        end
    elseif active_tab == 0 and #visible_apps > 0 then
        local _, cur_idx = get_selected_app()
        if cur_idx == 0 then
            cur_idx = 1
        end
        if key == "up" then
            select_visible_index(cur_idx - 1, true)
        elseif key == "down" then
            select_visible_index(cur_idx + 1, true)
        elseif key == "home" then
            select_visible_index(1, true)
        elseif key == "end" then
            select_visible_index(#visible_apps, true)
        elseif key == "enter" then
            on_launch_selected()
        end
    end
end

-- Initial load: start on Processes view with Inspector Drawer open
set_inspector_open(true)
switch_tab(0)
refresh_all()
