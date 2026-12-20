-- Shared configuration defaults for the MapStruct Neovim integration.

local M = {}

M.defaults = {
    -- Required: the Java IPC server jar (mapstruct-path-explorer.jar). No default, the user's config sets it;
    -- scripts/install_mapstruct_path_explorer_server.sh builds it into ~/tools/java-extensions/mapstruct/.
    jar_path = nil,

    -- Project classpath discovery.
    use_jdtls_classpath = true,
    classpath = nil,

    -- Java server process.
    java_cmd = "java",
    log_level = vim.log.levels.WARN,
    log_file = vim.fn.stdpath("log") .. "/mapstruct.nvim-server.log",

    -- IPC lifecycle. The JVM binds its socket in roughly 200-300 ms on a warm cache (over a
    -- second on a cold one), so the client polls for the socket file from the start and
    -- retries a refused connect instead of waiting a fixed head start; the timeout is generous
    -- because giving up leaves nothing useful behind (the process is terminated on failure).
    socket_dir = "/tmp",
    start_connect_delay_ms = 0,
    connect_timeout_ms = 10000,
    connect_poll_interval_ms = 50,
    heartbeat_interval_ms = 10000,
    request_timeout_ms = 5000,

    -- Completion retry policy for temporary classpath/compiler states.
    -- Delays back off exponentially: 250ms, 500ms -> ~750ms total. Kept short so a
    -- completion request never outlives the user's typing; longer compile windows are
    -- handled by simply re-triggering completion.
    path_retry_max_attempts = 3,
    path_retry_initial_delay_ms = 250,

    -- Verbose IPC payload dumps (vim.inspect of every request/response). Opt-in: very
    -- noisy (hundreds of log lines per completion response).
    log_ipc_payloads = false,

    -- MapStruct-aware references picker (reference_finder): any Snacks picker `layout` value, a
    -- preset name or a layout table.
    picker_layout = "vertical",
    -- jdtls `java.search.scope` for ONE plain `gr` in a project file ("all" | "main" | "projectOnly"),
    -- restored when the search has answered. "projectOnly" skips library sources (much faster when
    -- jdtls is configured with "all"). false = no switch: the search runs with the configured scope.
    project_search_scope = false,
    -- Test references, hidden in the picker until <C-t>: a reference whose file path, in lowercase,
    -- matches one of these Lua patterns. Write them in lowercase, e.g. "/integrationtest/" or "/src/it/".
    test_path_patterns = { "/test/" },
    -- JSON file that keeps the picker's <C-t> "show test references" choice across restarts.
    state_file = vim.fn.stdpath("state") .. "/mapstruct.nvim.json",

    -- Mapper files: completion and path goto work only in a Java buffer whose class name (file name
    -- without ".java", or the type of a jdt:// buffer) matches one of these Lua patterns. Unanchored,
    -- so "Mapper" also matches "MapperUtils"; use "Mapper$" for a suffix. The references picker (`gr`)
    -- does not use this option: it works in each Java file and finds the generated mapper code itself.
    mapper_file_patterns = { "Mapper" },
}

--- Options in effect: the merged options of the last `setup()`; nil before it.
---@type table|nil
M.options = nil

--- Return a copy of the default MapStruct options.
---@return table
function M.get_defaults()
    return vim.deepcopy(M.defaults)
end

--- Return the options in effect: those of the last `setup()`, else the defaults.
---@return table
function M.get()
    return M.options or M.get_defaults()
end

--- Merge caller options over MapStruct defaults without mutating the defaults table.
---@param opts? table
---@return table
function M.merge(opts)
    return vim.tbl_deep_extend("force", M.get_defaults(), opts or {})
end

return M
