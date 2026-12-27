local Path = require("plenary.path")
local Job = require("plenary.job")
local File = require("sdftools/util/fileutil")
local Common = require("sdftools/common")
local Config = require("sdftools/config")
local FileDeploy = require("sdftools/filedeploy")
local Dialog = require("sdftools/util/dialogutil")

local M = {}

-- Helper to recursively delete a directory
local function cleanup_temp_dir(dir_path)
    pcall(function()
        local p = Path:new(dir_path)
        if p:exists() then
            p:rm({ recursive = true })
        end
    end)
end

-- Copies project.json and creates a minimal standard SDF project skeleton in temp_dir
local function create_skeleton(temp_dir)
    local project_path = Common.projectsFilePath()
    if not File.fileExists(project_path) then
        error("project.json not found in current directory")
    end

    -- Copy project.json so the temp project inherits defaultAuthId
    local dest_project = Path:new(temp_dir):joinpath("project.json")
    Path:new(project_path):copy({ destination = dest_project })

    -- Use a minimal "src" layout so we don't copy Jest/build hooks from the real project.
    local config_path = Path:new(temp_dir, "suitecloud.config.js").filename
    File.writeFile(config_path, "module.exports = {\n  defaultProjectFolder: 'src',\n};\n")

    local dest_src = Path:new(temp_dir, "src")
    local dest_file_cabinet = Path:new(temp_dir, "src", "FileCabinet")
    dest_file_cabinet:mkdir({ parents = true })

    local manifest_path = dest_src:joinpath("manifest.xml").filename
    File.writeFile(
        manifest_path,
        table.concat({
            '<manifest projecttype="ACCOUNTCUSTOMIZATION">',
            "  <projectname>sdftools-compare</projectname>",
            "  <frameworkversion>1.0</frameworkversion>",
            "</manifest>",
        }, "\n")
    )

    local deploy_path = dest_src:joinpath("deploy.xml").filename
    File.writeFile(deploy_path, "<deploy></deploy>\n")

    return dest_src:absolute()
end

local function is_build_needed(ts_file, js_file)
    if not Config.options.runTSBuildOnFileUpload or not Config.options.typescriptBuildCommand then
        return false
    end

    local uv = vim.uv or vim.loop
    local ts_stat = uv.fs_stat(ts_file)
    local js_stat = uv.fs_stat(js_file)
    if ts_stat and js_stat then
        local ts_mtime = ts_stat.mtime.sec + (ts_stat.mtime.nsec or 0) * 1e-9
        local js_mtime = js_stat.mtime.sec + (js_stat.mtime.nsec or 0) * 1e-9
        if js_mtime > ts_mtime then
            return false
        end
    end

    return true
end

local function build_typescript(on_complete)
    vim.notify("Building TypeScript...", vim.log.levels.INFO)
    local job = Job:new({
        command = "sh",
        args = { "-c", Config.options.typescriptBuildCommand },
        cwd = vim.fn.getcwd(),
        on_exit = vim.schedule_wrap(function(j, return_val)
            if return_val ~= 0 then
                local stderr = table.concat(j:stderr_result(), "\n")
                on_complete(false, stderr)
                return
            end
            on_complete(true)
        end),
    })

    job:start()
end

-- Returns: local_abs_path, relative_sdf_path, temp_abs_path, source_file, is_ts
local function get_file_paths(temp_dir)
    local current_file = vim.api.nvim_buf_get_name(0)
    local ext = File.getFileExt(current_file)
    local cwd = vim.fn.getcwd():gsub("/+$", "")
    local relative_path_from_root = string.gsub(current_file, "^" .. vim.pesc(cwd) .. "/", "")
    local relative_sdf_path = nil
    local local_comparison_file = current_file
    local is_ts = false

    -- 1. Handle TypeScript vs JavaScript Resolution
    if ext == ".ts" then
        is_ts = true
        if Config.options.typescriptPath == nil then
            vim.notify("typescriptPath is not configured", vim.log.levels.ERROR)
            return nil
        end

        -- Get the SDF path (e.g. /SuiteScripts/MyScript.js)
        local sdf_path = FileDeploy.resolve_typescript_file("/" .. relative_path_from_root, Config.options.typescriptPath)
        if not sdf_path then
            vim.notify("Could not resolve TypeScript path to SuiteScript path", vim.log.levels.ERROR)
            return nil
        end
        relative_sdf_path = sdf_path

        -- Standard SDF structure: [cwd] / [sourceDir] / FileCabinet / SuiteScripts / ...
        local src_dir = Config.options.sourceDir or "src"
        local clean_sdf = string.sub(sdf_path, 2)
        local_comparison_file = Path:new(cwd, src_dir, "FileCabinet", clean_sdf).filename
    elseif ext == ".js" then
        relative_sdf_path = FileDeploy.resolve_javascript_file("/" .. relative_path_from_root)
        if not relative_sdf_path then
            vim.notify("Current file is not in a recognized SuiteScripts folder", vim.log.levels.ERROR)
            return nil
        end
    else
        vim.notify("Compare only supports .js or .ts files", vim.log.levels.WARN)
        return nil
    end

    -- 2. Calculate Temp Destination
    -- Matches the skeleton created in create_skeleton: [temp_dir] / src / FileCabinet / SuiteScripts / ...
    local clean_sdf = string.sub(relative_sdf_path, 2) -- remove leading /
    local temp_file_path = Path:new(temp_dir, "src", "FileCabinet", clean_sdf).filename

    return local_comparison_file, relative_sdf_path, temp_file_path, current_file, is_ts
end

local function collect_error_lines(job)
    local lines = job:stderr_result()
    if #lines == 0 then
        lines = job:result()
    end

    local result = { "Import Failed:" }
    for _, line in ipairs(lines) do
        for split_line in (line .. "\n"):gmatch("([^\r\n]*)\r?\n") do
            if split_line ~= "" then
                table.insert(result, split_line)
            end
        end
    end
    return result
end

local function run_suitecloud_import(temp_dir, sdf_path, on_complete)
    vim.notify("Importing " .. sdf_path .. " from NetSuite...", vim.log.levels.INFO)

    local job = Job:new({
        command = "suitecloud",
        args = { "file:import", "--paths", sdf_path },
        cwd = temp_dir, -- Run in the temp skeleton
        on_exit = vim.schedule_wrap(function(j, return_val)
            if return_val ~= 0 then
                Dialog.alert(collect_error_lines(j))
                on_complete(false)
                return
            end
            on_complete(true)
        end),
    })

    job:start()
end

local function split_lines(content)
    local lines = vim.split(content, "\n", { plain = true })
    if #lines > 0 and lines[#lines] == "" and content:sub(-1) == "\n" then
        table.remove(lines)
    end
    return lines
end

local function create_diff_buffer(name, lines, filetype)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true
    if filetype then
        vim.bo[buf].filetype = filetype
    end
    pcall(vim.api.nvim_buf_set_name, buf, name)
    return buf
end

local function open_diff_view(local_file, local_content, remote_content, sdf_path)
    local filename = vim.fn.fnamemodify(local_file, ":t")
    local filetype = vim.filetype.match({ filename = local_file }) or "javascript"
    local account = Common.getSuiteCloudAccount()

    local local_buf = create_diff_buffer("local:" .. filename, split_lines(local_content), filetype)
    local remote_buf = create_diff_buffer("remote:" .. filename, split_lines(remote_content), filetype)

    vim.cmd("tabnew")
    local local_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(local_win, local_buf)
    vim.wo[local_win].winbar = "%=Local: " .. sdf_path .. "%="
    vim.cmd("diffthis")

    vim.cmd("vsplit")
    local remote_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(remote_win, remote_buf)
    local remote_label = (account and account ~= "") and ("Remote (" .. account .. "): ") or "Remote: "
    vim.wo[remote_win].winbar = "%=" .. remote_label .. sdf_path .. "%="
    vim.cmd("diffthis")

    -- Focus the local window by default
    vim.api.nvim_set_current_win(local_win)

    -- Allow pressing 'q' from either diff buffer to close the tab and wipe both buffers
    for _, buf in ipairs({ local_buf, remote_buf }) do
        vim.keymap.set("n", "q", function()
            pcall(vim.cmd, "tabclose")
        end, { buffer = buf, noremap = true, silent = true, desc = "Close SDF diff tab" })
    end

    vim.notify("Comparison opened. Press 'q' to close.", vim.log.levels.INFO)
end

M.compare_current_file = function()
    -- 1. Create Temp Directory
    local temp_dir = vim.fn.tempname()
    local success, err = pcall(function() Path:new(temp_dir):mkdir() end)
    if not success then
        vim.notify("Failed to create temp directory: " .. tostring(err), vim.log.levels.ERROR)
        return
    end

    -- 2. Setup Skeleton
    local success_skel, err_skel = pcall(function() create_skeleton(temp_dir) end)
    if not success_skel then
        vim.notify("Failed to create project skeleton: " .. tostring(err_skel), vim.log.levels.ERROR)
        cleanup_temp_dir(temp_dir)
        return
    end

    -- 3. Resolve Paths
    local local_file, sdf_path, temp_file, source_file, is_ts = get_file_paths(temp_dir)
    if not local_file then
        cleanup_temp_dir(temp_dir)
        return
    end

    -- 4. Run TypeScript build (if needed) and SuiteCloud import in parallel
    local needs_build = is_ts and is_build_needed(source_file, local_file)
    local pending = needs_build and 2 or 1
    local build_ok, build_err = true, nil
    local import_ok = false
    local finalized = false

    local function finish()
        if finalized or pending > 0 then
            return
        end
        finalized = true

        if not build_ok then
            cleanup_temp_dir(temp_dir)
            vim.notify("TypeScript build failed: " .. tostring(build_err), vim.log.levels.ERROR)
            return
        end

        if not import_ok then
            cleanup_temp_dir(temp_dir)
            return
        end

        if not File.fileExists(local_file) then
            cleanup_temp_dir(temp_dir)
            vim.notify("Compiled JS file not found at: " .. local_file, vim.log.levels.ERROR)
            return
        end

        -- 5. Open Diff (or notify if identical, ignoring CRLF/LF differences)
        if not File.fileExists(temp_file) then
            cleanup_temp_dir(temp_dir)
            vim.notify("Import command succeeded but file not found at: " .. temp_file, vim.log.levels.ERROR)
            return
        end

        local local_content = File.readFile(local_file):gsub("\r\n", "\n")
        local remote_content = File.readFile(temp_file):gsub("\r\n", "\n")
        cleanup_temp_dir(temp_dir)

        if local_content == remote_content then
            Dialog.alert({ "Files are identical", sdf_path })
            return
        end

        open_diff_view(local_file, local_content, remote_content, sdf_path)
    end

    if needs_build then
        build_typescript(function(ok, err_msg)
            build_ok = ok
            build_err = err_msg
            pending = pending - 1
            finish()
        end)
    end

    run_suitecloud_import(temp_dir, sdf_path, function(ok)
        import_ok = ok
        pending = pending - 1
        finish()
    end)
end

return M
