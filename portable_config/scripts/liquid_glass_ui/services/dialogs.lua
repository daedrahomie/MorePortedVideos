--[[
    liquid_glass_ui / services / dialogs.lua

    Non-blocking native Windows dialogs backed by tools/lg-dialog.exe (WinExe,
    so no console flash). Each call marshals the picker into a subprocess and
    returns immediately; the callback fires when the JSON result arrives on
    stdout (or in the temporary --out file used by the fallback pickers).

    Only one picker may be active at a time. open_*() return true when a
    picker was started and false while another picker is still active.

    Lua 5.1 / LuaJIT only.
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local EXE_REL = "~~/tools/lg-dialog.exe"
local result_seq = 0
local busy = false

local exe_cached = nil

-- Single source of truth for scan_media(), CUE de-dup and the PowerShell filter.
local VIDEO_EXT_ORDER = {
    "mp4", "mkv", "avi", "mov", "webm", "flv", "ts", "m2ts", "mts",
    "wmv", "rmvb", "rm", "m4v", "mpg", "mpeg", "vob", "ogv", "ogm",
    "3gp", "3g2", "divx", "asf", "m2v", "f4v", "mxf", "y4m", "dv",
    "wtv", "hevc",
}
local AUDIO_EXT_ORDER = {
    -- common / lossless / hi-res audio containers and CUE sheets
    "mp3", "flac", "wav", "wv", "alac", "m4a", "m4b", "aac", "ogg",
    "oga", "opus", "wma", "ape", "tak", "tta", "dts", "dtshd", "ac3",
    "eac3", "mka", "dsf", "dff", "aiff", "aif", "cue", "amr", "midi",
    "mid", "ra", "mpc", "adts",
}
local MEDIA_EXT_ORDER = {}
local MEDIA_EXT = {}
local VIDEO_EXT = {}
local AUDIO_EXT = {}
local MEDIA_FILTER_PARTS = {}
local function register_exts(order, kind_table)
    for _, ext in ipairs(order) do
        kind_table[ext] = true
        if not MEDIA_EXT[ext] then
            MEDIA_EXT[ext] = true
            MEDIA_EXT_ORDER[#MEDIA_EXT_ORDER + 1] = ext
            MEDIA_FILTER_PARTS[#MEDIA_FILTER_PARTS + 1] = "*." .. ext
        end
    end
end
register_exts(VIDEO_EXT_ORDER, VIDEO_EXT)
register_exts(AUDIO_EXT_ORDER, AUDIO_EXT)
local MEDIA_FILTER = table.concat(MEDIA_FILTER_PARTS, ";")

-- The signed lg-dialog.exe only implements open-files/open-sub/open-folder/
-- open-url. Keep the same run()/JSON-result pipeline for these modes and use
-- its documented PowerShell/WinForms fallback branch.
local PS_ONLY_MODES = {
    ["open-playlist"] = true,
    ["open-feq"] = true,
}

-- ---------------------------------------------------------------- helpers

local function join(a, b)
    if not a or a == "" then
        return b
    end
    a = a:gsub("[/\\]+$", "")
    return a .. "\\" .. b
end

local function basename(p)
    if type(p) ~= "string" then
        return ""
    end
    return p:match("([^/\\]+)$") or p
end

local function dirname(p)
    if type(p) ~= "string" then
        return nil
    end
    p = p:gsub("[/\\]+$", "")
    local d = p:match("^(.*)[/\\][^/\\]+$")
    if d == nil or d == "" then
        return nil
    end
    return d
end

local function temp_dir()
    return os.getenv("TEMP") or os.getenv("TMP") or "."
end

--- Locate (and cache) the absolute path of lg-dialog.exe.
function M.locate()
    if exe_cached then
        return exe_cached
    end

    local ok, path = pcall(mp.command_native, { "expand-path", EXE_REL })
    if ok and type(path) == "string" and path ~= "" and not path:find("~~", 1, true) and utils.file_info(path) then
        exe_cached = path
        return exe_cached
    end

    local ok2, cfg = pcall(mp.find_config_file, ".")
    if ok2 and type(cfg) == "string" and cfg ~= "" then
        local cand = join(cfg, "tools\\lg-dialog.exe")
        if utils.file_info(cand) then
            exe_cached = cand
            return exe_cached
        end
    end

    return nil
end

--- True when the helper binary is present on disk.
function M.available()
    local p = M.locate()
    return p ~= nil and utils.file_info(p) ~= nil
end

-- Natural, case-insensitive ordering: "E02" before "E10".
local function natural_less(a, b)
    local i, j = 1, 1
    local la, lb = #a, #b

    while i <= la and j <= lb do
        local ca, cb = a:sub(i, i), b:sub(j, j)
        if ca:match("%d") and cb:match("%d") then
            local na = a:match("^%d+", i)
            local nb = b:match("^%d+", j)
            local va, vb = tonumber(na), tonumber(nb)
            if va ~= vb then
                return va < vb
            end
            i = i + #na
            j = j + #nb
        else
            local xa, xb = ca:lower(), cb:lower()
            if xa ~= xb then
                return xa < xb
            end
            i = i + 1
            j = j + 1
        end
    end

    return (la - i) < (lb - j)
end

--- Sibling .cue sheets referenced source audio basenames (lower-case key map).
--- Supports both `FILE "name.wav" WAVE` and unquoted `FILE name.wav WAVE`.
function M.cue_references(dir)
    local refs = {}
    if type(dir) ~= "string" or dir == "" then
        return refs
    end
    local entries = utils.readdir(dir, "files")
    if type(entries) ~= "table" then
        return refs
    end
    for _, name in ipairs(entries) do
        local ext = name:match("%.([^%.\\/]+)$")
        if ext and ext:lower() == "cue" then
            local f = io.open(join(dir, name), "rb")
            if f then
                local data = f:read("*a") or ""
                f:close()
                if data:sub(1, 3) == "\239\187\191" then
                    data = data:sub(4)
                end
                for line in (data .. "\n"):gmatch("([^\r\n]*)[\r\n]") do
                    local ref = line:match('^%s*[Ff][Ii][Ll][Ee]%s+"([^"]+)"')
                    if not ref then
                        ref = line:match("^%s*[Ff][Ii][Ll][Ee]%s+([^%s]+)")
                    end
                    if ref and ref ~= "" then
                        refs[basename(ref):lower()] = true
                    end
                end
            end
        end
    end
    return refs
end

--- True when `path` is an audio/image file referenced by a sibling CUE.
function M.cue_referenced(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local ext = path:match("%.([^%.\\/]+)$")
    ext = ext and ext:lower() or ""
    if ext == "cue" or not AUDIO_EXT[ext] then
        return false
    end
    local dir = dirname(path)
    if not dir then
        return false
    end
    return M.cue_references(dir)[basename(path):lower()] == true
end

--- Non-recursive scan of a folder for video/audio files, naturally sorted.
--- CUE is kept as a selectable container; its referenced underlying audio
--- files are hidden from this convenience scan to avoid double-enqueuing an
--- album as both one sheet and individual tracks. Explicit file selection is
--- untouched. Videos are never removed by this policy.
function M.scan_media(dir)
    if type(dir) ~= "string" or dir == "" then
        return {}
    end

    local entries = utils.readdir(dir, "files")
    if type(entries) ~= "table" then
        return {}
    end

    local cue_refs = M.cue_references(dir)
    local out = {}
    for _, name in ipairs(entries) do
        local ext = name:match("%.([^%.\\/]+)$")
        if ext and MEDIA_EXT[ext:lower()] then
            local lower = name:lower()
            local el = ext:lower()
            -- Only an audio/image file owned by a CUE is hidden. Video entries
            -- (even if a malformed CUE mentions them) are never removed.
            if el == "cue" or not (AUDIO_EXT[el] and cue_refs[lower]) then
                out[#out + 1] = join(dir, name)
            end
        end
    end

    table.sort(out, natural_less)
    return out
end

-- ---------------------------------------------------------------- runner

local function locate_dll()
    local ok, p = pcall(mp.command_native, { "expand-path", "~~/tools/lg-dialog/bin/Release/net8.0-windows/win-x64/lg-dialog.dll" })
    if ok and type(p) == "string" and utils.file_info(p) then
        return p
    end
    return nil
end

local function trim_result_text(s)
    if type(s) ~= "string" then
        return ""
    end
    while true do
        local before = s
        s = s:gsub("^%s+", ""):gsub("%s+$", "")
        if s:sub(1, 3) == "\239\187\191" then
            s = s:sub(4)
        end
        if s == before then
            return s
        end
    end
end

--- Parse one JSON result. A single JSON string is normalised to a one-item list.
--- Returns nil when the text is not a usable result (empty output, logging, ...).
local function parse_result_text(text)
    text = trim_result_text(text)
    if text == "" then
        return nil
    end
    local first = text:sub(1, 1)
    if first ~= "[" and first ~= '"' then
        return nil
    end
    local ok, parsed = pcall(utils.parse_json, text)
    if not ok then
        return nil
    end
    if type(parsed) == "string" then
        return { parsed }
    end
    if type(parsed) == "table" then
        return parsed
    end
    return nil
end

--- Collect the result from stdout, the --out file, or stderr (in that order).
--- The temporary file is always removed, whether it exists or not.
--- Returns (list, has_result); has_result lets a failed helper with valid JSON
--- on stdout finish normally instead of opening the next fallback dialog.
local function read_result_file(tmp, mode, stdout, stderr)
    local file_data = nil
    local f = io.open(tmp, "rb")
    if f then
        local read_ok, data = pcall(f.read, f, "*a")
        f:close()
        if read_ok then
            file_data = data
        end
    end
    os.remove(tmp)

    local sources = { stdout, file_data, stderr }
    for i = 1, 3 do
        local parsed = parse_result_text(sources[i])
        if parsed ~= nil then
            return parsed, true
        end
    end
    if mp and mp.msg then
        local had_output = type(file_data) == "string" and trim_result_text(file_data) ~= ""
        for i = 1, 3, 2 do
            if type(sources[i]) == "string" and trim_result_text(sources[i]) ~= "" then
                had_output = true
            end
        end
        if had_output then
            mp.msg.verbose("dialogs: no usable JSON result for " .. tostring(mode))
        end
    end
    return {}, false
end

local function ps_fallback_script(mode, tmp)
    local out_esc = tmp:gsub("'", "''")
    if mode == "open-files" then
        return table.concat({
            "Add-Type -AssemblyName System.Windows.Forms;",
            "[System.Windows.Forms.Application]::EnableVisualStyles();",
            "$d = New-Object System.Windows.Forms.OpenFileDialog;",
            "$d.Title = '打开媒体文件';",
            "$d.Multiselect = $true;",
            "$d.Filter = '媒体文件|" .. MEDIA_FILTER .. "|所有文件|*.*';",
            "$res = @(); if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $res = @($d.FileNames) };",
            "$json = if ($res.Count -eq 0) { '[]' } elseif ($res.Count -eq 1) { '[' + (ConvertTo-Json $res[0] -Compress) + ']' } else { ConvertTo-Json $res -Compress };",
            "[System.IO.File]::WriteAllText('" .. out_esc .. "', $json, (New-Object System.Text.UTF8Encoding($false)))",
        }, " ")
    elseif mode == "open-sub" then
        return table.concat({
            "Add-Type -AssemblyName System.Windows.Forms;",
            "[System.Windows.Forms.Application]::EnableVisualStyles();",
            "$d = New-Object System.Windows.Forms.OpenFileDialog;",
            "$d.Title = '加载外挂字幕';",
            "$d.Multiselect = $false;",
            "$d.Filter = '字幕文件|*.ass;*.ssa;*.srt;*.vtt;*.sub;*.idx;*.sup;*.lrc|所有文件|*.*';",
            "$res = @(); if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $res = @($d.FileName) };",
            "$json = if ($res.Count -eq 0) { '[]' } else { '[' + (ConvertTo-Json $res[0] -Compress) + ']' };",
            "[System.IO.File]::WriteAllText('" .. out_esc .. "', $json, (New-Object System.Text.UTF8Encoding($false)))",
        }, " ")
    elseif mode == "open-folder" then
        return table.concat({
            "Add-Type -AssemblyName System.Windows.Forms;",
            "[System.Windows.Forms.Application]::EnableVisualStyles();",
            "$d = New-Object System.Windows.Forms.FolderBrowserDialog;",
            "$d.Description = '选择包含音视频的文件夹';",
            "$res = @(); if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK -and $d.SelectedPath) { $res = @($d.SelectedPath) };",
            "$json = if ($res.Count -eq 0) { '[]' } else { '[' + (ConvertTo-Json $res[0] -Compress) + ']' };",
            "[System.IO.File]::WriteAllText('" .. out_esc .. "', $json, (New-Object System.Text.UTF8Encoding($false)))",
        }, " ")
    elseif mode == "open-url" then
        return table.concat({
            "Add-Type -AssemblyName Microsoft.VisualBasic;",
            "$u = [Microsoft.VisualBasic.Interaction]::InputBox('请输入网络流媒体地址 (HTTP / HTTPS / RTSP / M3U8)：', '打开网络流', '');",
            "$res = @(); if ($u -and $u.Trim()) { $res = @($u.Trim()) };",
            "$json = if ($res.Count -eq 0) { '[]' } else { '[' + (ConvertTo-Json $res[0] -Compress) + ']' };",
            "[System.IO.File]::WriteAllText('" .. out_esc .. "', $json, (New-Object System.Text.UTF8Encoding($false)))",
        }, " ")
    elseif mode == "open-playlist" then
        return table.concat({
            "Add-Type -AssemblyName System.Windows.Forms;",
            "[System.Windows.Forms.Application]::EnableVisualStyles();",
            "$d = New-Object System.Windows.Forms.OpenFileDialog;",
            "$d.Title = '导入播放列表文件';",
            "$d.Multiselect = $false;",
            "$d.Filter = '播放列表|*.m3u;*.m3u8;*.pls;*.dpl;*.cue|所有文件|*.*';",
            "$res = @(); if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $res = @($d.FileName) };",
            "$json = if ($res.Count -eq 0) { '[]' } else { '[' + (ConvertTo-Json $res[0] -Compress) + ']' };",
            "[System.IO.File]::WriteAllText('" .. out_esc .. "', $json, (New-Object System.Text.UTF8Encoding($false)))",
        }, " ")
    elseif mode == "open-feq" then
        return table.concat({
            "Add-Type -AssemblyName System.Windows.Forms;",
            "[System.Windows.Forms.Application]::EnableVisualStyles();",
            "$d = New-Object System.Windows.Forms.OpenFileDialog;",
            "$d.Title = '导入 foobar2000 均衡器预设';",
            "$d.Multiselect = $false;",
            "$d.Filter = 'foobar2000 EQ 预设 (*.feq)|*.feq|所有文件|*.*';",
            "$res = @(); if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $res = @($d.FileName) };",
            "$json = if ($res.Count -eq 0) { '[]' } else { '[' + (ConvertTo-Json $res[0] -Compress) + ']' };",
            "[System.IO.File]::WriteAllText('" .. out_esc .. "', $json, (New-Object System.Text.UTF8Encoding($false)))",
        }, " ")
    end
    return nil
end

local function run(mode, cb)
    if busy then
        return false
    end
    busy = true

    local exe = M.locate()
    local dll = locate_dll()

    result_seq = result_seq + 1
    local tmp = join(temp_dir(), "lg_dlg_" .. tostring(os.time()) .. "_" .. result_seq .. ".json")
    local finished = false

    -- Terminal state of one picker flow. Release before invoking user code so
    -- an exception (or a callback that opens another picker) cannot wedge busy.
    local function finalize(list)
        if finished then
            return
        end
        finished = true
        os.remove(tmp)
        busy = false
        if cb then
            local ok, err = pcall(cb, list)
            if not ok and mp and mp.msg then
                mp.msg.warn("dialogs: callback failed for " .. tostring(mode) .. ": " .. tostring(err))
            end
        end
    end

    local function invoke_args(args, on_fail_fallback)
        local settled = false
        local flow_started = true

        local function once(success, res)
            if settled then
                return
            end
            settled = true
            flow_started = false
            if finished then
                return
            end
            local rtype = type(res)
            local status = (rtype == "table") and tonumber(res.status) or -1
            if status == nil then
                status = -1
            end
            local stdout = (rtype == "table") and res.stdout or nil
            local stderr = (rtype == "table") and res.stderr or nil
            local list, has_result = read_result_file(tmp, mode, stdout, stderr)

            if not success or status ~= 0 then
                if has_result then
                    finalize(list)
                    return
                end
                if on_fail_fallback then
                    local fb_ok, fb_started = pcall(on_fail_fallback)
                    if fb_ok then
                        flow_started = (fb_started == true)
                        return
                    end
                end
                finalize({})
                return
            end
            finalize(list)
        end

        local ok, started = pcall(mp.command_native_async, {
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = args,
        }, once)
        if not ok or not started then
            if settled then
                return flow_started
            end
            settled = true
            if on_fail_fallback then
                local fb_ok, fb_started = pcall(on_fail_fallback)
                if fb_ok then
                    return fb_started == true
                end
            end
            finalize({})
            return false
        end
        return true
    end

    local function run_ps_fallback()
        local script = ps_fallback_script(mode, tmp)
        if not script then
            finalize({})
            return false
        end
        return invoke_args({
            "powershell.exe", "-NoProfile", "-NonInteractive",
            "-WindowStyle", "Hidden", "-STA", "-ExecutionPolicy", "Bypass",
            "-Command", script,
        }, nil)
    end

    if not PS_ONLY_MODES[mode] and exe and utils.file_info(exe) then
        local next_fb = dll and function()
            return invoke_args({ "dotnet", dll, mode, "--out", tmp }, run_ps_fallback)
        end or run_ps_fallback
        return invoke_args({ exe, mode, "--out", tmp }, next_fb) == true
    elseif not PS_ONLY_MODES[mode] and dll then
        return invoke_args({ "dotnet", dll, mode, "--out", tmp }, run_ps_fallback) == true
    else
        return run_ps_fallback() == true
    end
end

-- ---------------------------------------------------------------- public API

--- Multi-select video/audio picker. cb(paths_list)
function M.open_files(cb)
    return run("open-files", function(list)
        local paths = {}
        for _, p in ipairs(list) do
            if type(p) == "string" and p ~= "" then
                paths[#paths + 1] = p
            end
        end
        if cb then
            cb(paths)
        end
    end)
end

--- Folder picker + 1-level media scan. cb(media_paths_list, folder_path)
function M.open_folder(cb)
    return run("open-folder", function(list)
        local folder = nil
        for _, p in ipairs(list) do
            if type(p) == "string" and p ~= "" then
                folder = p
                break
            end
        end

        if not folder then
            if cb then
                cb({}, nil)
            end
            return
        end

        local media = M.scan_media(folder)
        if cb then
            cb(media, folder)
        end
    end)
end

--- Subtitle picker. cb(sub_path or nil)
function M.open_subtitle(cb)
    return run("open-sub", function(list)
        local sub = nil
        for _, p in ipairs(list) do
            if type(p) == "string" and p ~= "" then
                sub = p
                break
            end
        end
        if cb then
            cb(sub)
        end
    end)
end

--- URL prompt. cb(url_str or nil)
function M.open_url(cb)
    return run("open-url", function(list)
        local url = nil
        for _, p in ipairs(list) do
            if type(p) == "string" and p ~= "" then
                url = p
                break
            end
        end
        if cb then
            cb(url)
        end
    end)
end

--- Playlist file picker (.m3u/.m3u8/.pls/.dpl/.cue). cb(path or nil)
function M.open_playlist(cb)
    return run("open-playlist", function(list)
        local path = nil
        for _, p in ipairs(list) do
            if type(p) == "string" and p ~= "" then
                path = p
                break
            end
        end
        if cb then
            cb(path)
        end
    end)
end

--- foobar2000 EQ preset picker (*.feq, single select). cb(path or nil)
function M.open_eq_preset(cb)
    return run("open-feq", function(list)
        local path = nil
        for _, p in ipairs(list) do
            if type(p) == "string" and p ~= "" then
                path = p
                break
            end
        end
        if cb then
            cb(path)
        end
    end)
end

return M
