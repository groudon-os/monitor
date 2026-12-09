-- Monitor.app (System Monitor) controller (Kahlua Lua 5.5)

local PAGES = { "view-resources", "view-apps", "view-system" }
local DEFAULT_VOLUME_BLOCKS = 4096 -- 16 MiB default GFS disk image (4 KiB blocks)
local GFS_HEADER_BLOCKS = 4        -- Superblock 0, Superblock 1, RootBlock, AllocBlock
local MAX_SCAN_DIRS = 64

local launch_paths = {}

local STANDARD_APPS = {
    { name = "Calculator.app",  runtime = "Kahlua 5.5 • Isolated Job • permissions = []" },
    { name = "Code.app",        runtime = "Native GEX1 • Strict W^X • storage_folder" },
    { name = "Files.app",       runtime = "Kahlua 5.5 • Isolated Job • storage_folder, system_settings" },
    { name = "ImageViewer.app", runtime = "Kahlua 5.5 • Isolated Job • storage_folder" },
    { name = "Monitor.app",     runtime = "Kahlua 5.5 • Isolated Job • system_settings, storage_folder" },
    { name = "Onboarding.app",  runtime = "Kahlua 5.5 • Isolated Job • system_settings" },
    { name = "Settings.app",    runtime = "Kahlua 5.5 • Isolated Job • system_settings, storage_folder" },
    { name = "Showcase.app",    runtime = "Kahlua 5.5 • Isolated Job • permissions = []" },
    { name = "Terminal.app",    runtime = "Native GEX1 • Strict W^X • console_stream" }
}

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
        return "computer"
    elseif string.find(low, "showcase", 1, true) ~= nil then
        return "applications-development"
    elseif string.find(low, "onboard", 1, true) ~= nil or string.find(low, "welcome", 1, true) ~= nil then
        return "preferences-desktop"
    end
    return "application-x-executable"
end

local function runtime_desc_for(ent)
    local low = string.lower(ent.name)
    local sz_str = format_bytes(ent.size or 0)
    if string.find(low, "terminal", 1, true) ~= nil or string.find(low, "code", 1, true) ~= nil then
        return "Native GEX1 • Strict W^X • Isolated Job • " .. sz_str
    elseif ent.is_app then
        return "Kahlua 5.5 • Shared RO milotic.gex • Isolated Job • " .. sz_str
    end
    return "GEX1 Binary • Strict W^X • " .. sz_str
end

local function add_app_row(idx, title, subtitle, icon_name, launch_path)
    local row_id = ui_add("apps-list", {
        tag = "box",
        class = "app-row-card"
    })
    if row_id == nil then
        return
    end

    local left_id = ui_add(row_id, {
        tag = "box",
        class = "app-row-left"
    })
    if left_id ~= nil then
        ui_add(left_id, {
            tag = "icon",
            name = icon_name,
            size = 28
        })
        local col_id = ui_add(left_id, {
            tag = "box",
            class = "tight grow-col"
        })
        if col_id ~= nil then
            ui_add(col_id, {
                tag = "label",
                class = "app-row-title",
                text = title
            })
            ui_add(col_id, {
                tag = "label",
                class = "caption",
                text = subtitle
            })
        end
    end

    local btn_id = "btn-launch-" .. tostring(idx)
    launch_paths[btn_id] = launch_path
    ui_add(row_id, {
        tag = "button",
        id = btn_id,
        class = "app-launch-btn",
        text = "Launch",
        on_click = "on_launch_app"
    })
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

local function refresh_hardware()
    local info = ui_sys_info()
    local cores = 1
    local ram_mib = 256
    local arch = "x86_64"
    local version = "0.1.0"
    local summary = "Groudon OS 0.1.0"
    local scale_q16 = 65536

    if info ~= nil then
        if info.cores ~= nil then cores = info.cores end
        if info.ram_mib ~= nil then ram_mib = info.ram_mib end
        if info.arch ~= nil then arch = tostring(info.arch) end
        if info.version ~= nil then version = tostring(info.version) end
        if info.summary ~= nil then summary = tostring(info.summary) end
        if info.scale_q16 ~= nil then scale_q16 = info.scale_q16 end
    end

    local core_noun = " Cores"
    if cores == 1 then
        core_noun = " Core"
    end

    ui_set_text("cpu-arch-badge", arch)
    ui_set_text("cpu-cores-val", tostring(cores) .. core_noun)
    ui_set_text("cpu-idle-val", "Port-Blocked")
    ui_set_text("cpu-scale-val", format_scale_q16(scale_q16))
    ui_set_text("cpu-summary", "Live GroudonSysPage • " .. arch .. " • " .. tostring(cores) .. core_noun .. " online")

    ui_set_text("ram-badge", tostring(ram_mib) .. " MiB")
    ui_set_text("ram-val", tostring(ram_mib) .. " MiB Total")
    local frames = ram_mib * 256
    ui_set_text("ram-alloc-lbl", tostring(frames) .. " × 4 KiB")
    ui_set_text("ram-wx-val", "0 RWX Pages")
    ui_set_text("ram-iso-val", "Per-App VmSpace")
    ui_set_text("ram-summary", "Physical memory reported by GroudonSysPage (" .. tostring(frames) .. " frames)")

    ui_set_text("os-ver-badge", "Groudon " .. version)
    ui_set_text("sys-banner-line", summary)
    ui_set_text("sys-hero-sub", summary)
    ui_set_text("sys-arch-pill", arch)
end

local function refresh_storage()
    local block_bytes = 4096
    local vol = fs_volume_info()
    if vol ~= nil and vol.block_bytes ~= nil and vol.block_bytes > 0 then
        block_bytes = vol.block_bytes
    end

    -- Real recursive multi-directory GFS scan across /, /apps, /settings, /home, /.trash, etc.
    local queue = { "/" }
    local head = 1
    local visited = { ["/"] = true }
    local top_dirs = { "/" }

    local total_files = 0
    local total_dirs = 0
    local total_bytes = 0
    local file_blocks = 0
    local scanned_any = false

    while head <= #queue and head <= MAX_SCAN_DIRS do
        local cur = queue[head]
        head = head + 1
        local entries = ui_list_dir(cur)
        if entries ~= nil and #entries > 0 then
            scanned_any = true
            for i = 1, #entries do
                local e = entries[i]
                if e.is_dir then
                    total_dirs = total_dirs + 1
                    local child_path = "/" .. e.name
                    if cur ~= "/" then
                        child_path = cur .. "/" .. e.name
                    else
                        table.insert(top_dirs, child_path)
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

    ui_set_text("gfs-blocks-badge", tostring(math.floor(block_bytes / 1024)) .. " KiB Blocks")
    ui_set_text("gfs-files-val", tostring(total_files))
    ui_set_text("gfs-dirs-val", tostring(total_dirs))
    ui_set_text("gfs-free-val", tostring(total_used_blocks) .. " / " .. tostring(free_blocks))

    if scanned_any then
        ui_set_text("gfs-subtitle", "Scanned " .. table.concat(top_dirs, " · "))
    else
        ui_set_text("gfs-subtitle", "Transactional block storage with atomic CoW commits")
    end

    if total_files == 0 and total_dirs == 0 then
        ui_set_text("gfs-usage-text", "Volume mounted (storage_folder handle unavailable)")
        ui_set_text("gfs-pct-text", "0.0% of 16 MiB")
        ui_set_value("gfs-bar", 0)
    else
        local permille = math.floor((total_used_blocks * 1000) / cap_blocks)
        if permille > 1000 then
            permille = 1000
        end
        local pct_whole = math.floor(permille / 10)
        local pct_tenths = permille % 10
        ui_set_text("gfs-usage-text", format_bytes(total_bytes) .. " across " .. tostring(total_used_blocks) .. " allocated blocks")
        ui_set_text("gfs-pct-text", tostring(pct_whole) .. "." .. tostring(pct_tenths) .. "% of 16 MiB")
        ui_set_value("gfs-bar", permille)
    end
end

local function refresh_apps()
    ui_clear("apps-list")
    launch_paths = {}

    local entries = ui_list_dir("/apps")
    if entries ~= nil and #entries > 0 then
        local app_count = 0
        for i = 1, #entries do
            local ent = entries[i]
            if not ent.is_dir and ent.is_app then
                app_count = app_count + 1
                add_app_row(
                    app_count,
                    ent.name,
                    runtime_desc_for(ent),
                    app_icon_for(ent.name),
                    "/apps/" .. ent.name
                )
            end
        end
        if app_count > 0 then
            local noun = " Bundles"
            if app_count == 1 then noun = " Bundle" end
            ui_set_text("apps-count-badge", tostring(app_count) .. noun)
            ui_set_text("apps-subtitle", "Live GFS discovery from /apps/*.app — each app runs in an isolated Job.")
            return
        end
    end

    -- Honest fallback when storage_folder handle is not attached in Slot 7
    ui_set_text("apps-count-badge", tostring(#STANDARD_APPS) .. " Launchers")
    ui_set_text("apps-subtitle", "Standard Rayquaza session launchers (grant storage_folder for live /apps directory scan).")
    for i = 1, #STANDARD_APPS do
        local item = STANDARD_APPS[i]
        add_app_row(
            i,
            item.name,
            item.runtime,
            app_icon_for(item.name),
            "/apps/" .. item.name
        )
    end
end

local function refresh_all()
    refresh_hardware()
    refresh_storage()
    refresh_apps()
end

function on_tab_change(idx)
    local target = PAGES[idx + 1]
    if target ~= nil then
        ui_set_active("mon-stack", target)
    end
end

function on_refresh()
    refresh_all()
    ui_show_toast("Telemetry refreshed")
end

function on_launch_app(btn_id)
    local path = launch_paths[btn_id]
    if path == nil then
        return
    end
    ui_launch_app(path)
    ui_show_toast("Launching " .. path)
end

function on_key(key, mods)
    if key == "f5" or key == "r" then
        on_refresh()
    elseif key == "1" then
        ui_set_value("mon-tabs", 0)
        ui_set_active("mon-stack", "view-resources")
    elseif key == "2" then
        ui_set_value("mon-tabs", 1)
        ui_set_active("mon-stack", "view-apps")
    elseif key == "3" then
        ui_set_value("mon-tabs", 2)
        ui_set_active("mon-stack", "view-system")
    end
end

refresh_all()
