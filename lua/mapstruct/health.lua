-- `:checkhealth mapstruct`: the plugins, the options, Java, jdtls and the state of the Java server, with the
-- round-trip time of one ping.
--
-- The check does not start the server: it only reports its state. The health buffer is the current buffer when the
-- check runs, so jdtls is checked through the buffers that each jdtls client is attached to.

local config = require("mapstruct.config")

local M = {}

-- The longest wait for the answer to the ping. `:checkhealth` is synchronous, so the check waits for it.
local PING_TIMEOUT_MS = 1000
-- The server needs this Java version or later.
local MIN_JAVA_VERSION = 25
local INSTALL_SCRIPT = "scripts/install_mapstruct_path_explorer_server.sh"

local REQUIRED = {
    { "reef.log", "sergii-dudar/reef.nvim" },
    { "snacks", "folke/snacks.nvim" },
}
-- Plugins without which one feature does not work: module, repo, the feature.
local FEATURE = {
    { "blink.cmp", "saghen/blink.cmp", "no path completion: the completion source needs it" },
    { "goto-preview", "rmagatti/goto-preview", "optional: go to definition in a float" },
}

--- Report the plugins and the Java Treesitter parser.
---@return boolean required_ok all required plugins load
local function check_plugins()
    vim.health.start("mapstruct: plugins")
    local required_ok = true
    for _, dep in ipairs(REQUIRED) do
        if pcall(require, dep[1]) then
            vim.health.ok(dep[2])
        else
            required_ok = false
            vim.health.error(dep[2] .. " is missing (required)")
        end
    end
    for _, dep in ipairs(FEATURE) do
        if pcall(require, dep[1]) then
            vim.health.ok(dep[2])
        else
            vim.health.warn(dep[2] .. " is missing (" .. dep[3] .. ")")
        end
    end
    local ok, added = pcall(vim.treesitter.language.add, "java")
    if ok and added then
        vim.health.ok("Java Treesitter parser")
    else
        vim.health.error("Java Treesitter parser is missing: the mapping under the cursor cannot be found")
    end
    return required_ok
end

--- Report whether `setup()` ran, the server jar and the mapper file patterns.
---@return table opts the options in effect: those of `setup()`, else the defaults
local function check_setup()
    vim.health.start("mapstruct: setup")
    local opts = config.options
    if opts then
        vim.health.ok("setup() was called")
    else
        vim.health.warn("setup() was not called: the checks below use the default options")
        opts = config.get_defaults()
    end

    if not opts.jar_path then
        vim.health.error("jar_path is not set (required): build the jar with " .. INSTALL_SCRIPT .. " and set it")
    else
        local jar = vim.fn.expand(opts.jar_path) -- the same expansion as setup()
        if vim.fn.filereadable(jar) == 1 then
            vim.health.ok("jar_path: " .. jar)
        else
            vim.health.error("jar_path not found: " .. jar .. " (run " .. INSTALL_SCRIPT .. ")")
        end
    end

    local patterns = vim.tbl_map(function(pattern)
        return '"' .. pattern .. '"'
    end, opts.mapper_file_patterns or {})
    vim.health.info("mapper_file_patterns: " .. table.concat(patterns, ", "))
    return opts
end

--- Return the major version of a Java command, from the output of `java -version`.
---@param java_cmd string
---@return integer|nil version
---@return string|nil err
local function java_major_version(java_cmd)
    local ok, result = pcall(function()
        return vim.system({ java_cmd, "-version" }, { text = true }):wait(5000)
    end)
    if not ok then
        return nil, tostring(result)
    end
    if result.code ~= 0 then
        return nil, "exit code " .. result.code
    end
    -- `java -version` writes to stderr: openjdk version "25.0.1" ..., or java version "1.8.0_402" ... for Java 8.
    local version = ((result.stderr or "") .. (result.stdout or "")):match('version "([^"]+)"')
    if not version then
        return nil, "unknown output of -version"
    end
    return tonumber(version:match("^1%.(%d+)") or version:match("^(%d+)"))
end

--- Report the Java command of the server.
---@param opts table
local function check_java(opts)
    vim.health.start("mapstruct: Java")
    local java_cmd = opts.java_cmd or "java"
    if vim.fn.executable(java_cmd) ~= 1 then
        vim.health.error("java_cmd is not executable: " .. java_cmd .. " (the server cannot start)")
    else
        local version, err = java_major_version(java_cmd)
        if not version then
            vim.health.warn("cannot read the Java version of " .. java_cmd .. ": " .. (err or "no version"))
        elseif version < MIN_JAVA_VERSION then
            vim.health.error(
                string.format("%s is Java %d: the server needs Java %d or later", java_cmd, version, MIN_JAVA_VERSION)
            )
        else
            vim.health.ok(string.format("%s: Java %d", java_cmd, version))
        end
    end
end

--- Report each jdtls client and whether it has loaded the project.
--- jdtls is always necessary: it resolves the types of the mapper method. `use_jdtls_classpath`
--- only selects where the server classpath comes from.
---@param opts table
local function check_jdtls(opts)
    vim.health.start("mapstruct: jdtls")
    if opts.use_jdtls_classpath == false then
        vim.health.info("use_jdtls_classpath is false: the server classpath comes from the classpath option")
    end
    local clients = vim.lsp.get_clients({ name = "jdtls" })
    if #clients == 0 then
        vim.health.info("jdtls is not attached: open a Java file of the project")
        return
    end
    local classpath = require("reef.java.classpath")
    for _, client in ipairs(clients) do
        local label = "jdtls (" .. (client.root_dir or "no root") .. ")"
        local bufnr = next(client.attached_buffers)
        if not bufnr then
            -- The ready check asks jdtls through a buffer of the client.
            vim.health.info(label .. ": no attached buffer, open a Java file of the project to check it")
        elseif classpath.is_jdtls_ready(bufnr) then
            vim.health.ok(label .. ": ready")
        else
            vim.health.info(label .. ": not ready yet, the server starts when jdtls has loaded the project")
        end
    end
end

--- Send one ping to the server and wait for the answer.
---@return number|nil ms the round-trip time, nil when no answer came
---@return string|nil err
local function ping()
    local done, elapsed_ms, ping_err = false, nil, nil
    local start = vim.uv.hrtime()
    require("mapstruct").ping(function(_, err)
        done = true
        elapsed_ms = (vim.uv.hrtime() - start) / 1e6
        ping_err = err
    end)
    if not vim.wait(PING_TIMEOUT_MS, function()
        return done
    end, 1) then
        return nil, string.format("no answer in %d ms", PING_TIMEOUT_MS)
    end
    if ping_err then
        return nil, ping_err
    end
    return elapsed_ms
end

--- Report the state of the Java server, the round-trip time of one ping when it is connected, and the log files.
---@param opts table
local function check_server(opts)
    vim.health.start("mapstruct: server")
    local status = require("mapstruct.server").get_status()
    -- Connected first: the IPC client is connected a moment before the server clears its starting flag.
    if status.running and status.ipc_status.connected then
        vim.health.ok("running, socket: " .. status.socket_path)
        local ms, err = ping()
        if ms then
            vim.health.ok(string.format("ping: %.1f ms", ms))
        else
            vim.health.warn("ping failed: " .. err .. " (:MapStructRestart)")
        end
    elseif status.starting then
        vim.health.info("starting")
    elseif not status.running then
        vim.health.info(
            "not running: it starts at the first completion in a mapper file, or with :MapStructServerStart"
        )
    else
        vim.health.warn(
            "running, but the socket is not connected: "
                .. (status.socket_path or "no socket")
                .. " (:MapStructRestart)"
        )
    end
    vim.health.info("Neovim log: " .. vim.fn.stdpath("log") .. "/mapstruct.nvim.log")
    -- A falsy log_file is not passed to the server (server.lua): the server then writes to its own default file.
    if opts.log_file then
        vim.health.info("server log: " .. vim.fn.expand(opts.log_file))
    else
        vim.health.info("server log: the default of the server (log_file is not set)")
    end
end

--- Run the health check.
function M.check()
    local required_ok = check_plugins()
    local opts = check_setup()
    check_java(opts)
    if not required_ok then
        vim.health.start("mapstruct: jdtls and server")
        vim.health.info("not checked: install the required plugins first")
        return
    end
    check_jdtls(opts)
    check_server(opts)
end

return M
