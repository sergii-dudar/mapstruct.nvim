-- MapStruct Path Explorer - Isolated Module
-- Provides MapStruct completion functionality independent of any completion framework
-- Can be used with blink.cmp, nvim-cmp, or standalone

local config = require("mapstruct.config")
local server = require("mapstruct.server")
local ipc_client = require("mapstruct.ipc_client")
local context = require("mapstruct.context")
local classpath_util = require("reef.java.classpath")
local logging_util = require("reef.log")
local log = logging_util.new({ name = "MapStruct", filename = "mapstruct.nvim.log" })
local spinner = require("reef.ui.spinner")

local M = {}

-- Module state
local state = {
    initialized = false,
    jar_path = nil,
    use_jdtls_classpath = config.defaults.use_jdtls_classpath,
    -- A server start is in flight: further callers queue in start_waiters and are all answered
    -- by that start's outcome (see ensure_server_running).
    start_in_progress = false,
    start_waiters = {},
    -- The last failed start, { at = <uv.now()>, err = <string> }: no new start for
    -- START_RETRY_PAUSE_MS after it (see ensure_server_running). nil after a good start.
    last_start_failure = nil,
    -- Why the module is not initialized: the error of the last failed setup(); nil before
    -- setup() and after a good one.
    init_error = nil,
    opts = config.get_defaults(),
}

local uv = vim.uv or vim.loop

local commands_setup = false
local cleanup_augroup = nil
local ensure_server_running

local NOT_INITIALIZED = "MapStruct is not initialized: call setup() with jar_path"

-- After a failed start, requests get its error for this time instead of a new start: a cause
-- that does not go away by itself (wrong Java version, broken jar) must not start a Java
-- process for each completion request. :MapStructRestart and :MapStructServerStart ignore it.
local START_RETRY_PAUSE_MS = 10000

-- The "jdtls is not ready" notification shows one time in this interval, not for each request.
local JDTLS_NOT_READY_NOTIFY_INTERVAL_MS = 10000
local last_jdtls_not_ready_notify = nil

--- Set log level for all MapStruct modules.
---@param level string|number
function M.set_log_level(level)
    local numeric_level = logging_util.level_to_number(level)
    log.set_level(numeric_level)
    server.set_log_level(numeric_level)
    ipc_client.set_log_level(numeric_level)
    context.set_log_level(numeric_level)
    classpath_util.set_log_level(numeric_level)
end

--- Return effective options after applying MapStruct defaults.
---@param opts? table
---@return table
function M.default_opts(opts)
    return config.merge(opts)
end

--- Setup user commands for debugging and control.
local function setup_commands()
    if commands_setup then
        return
    end

    commands_setup = true

    vim.api.nvim_create_user_command("MapStructStatus", function()
        local status = M.get_status()

        print("MapStruct Server Status:")
        print("  Initialized: " .. tostring(status.initialized))
        print("  Server Running: " .. tostring(status.server_running))
        print("  Server Starting: " .. tostring(status.server_starting))
        print("  Socket: " .. (status.socket_path or "N/A"))
        print("  Jar: " .. (status.jar_path or "N/A"))
        print("  IPC Connected: " .. tostring(status.ipc_connected))
        print("  Pending Requests: " .. status.pending_requests)
        print("")
        print("jdtls Status:")
        print("  Ready: " .. tostring(status.jdtls_ready))
        if not status.jdtls_ready then
            print("  Note: Server will not start until jdtls is ready")
        end
    end, { desc = "Show MapStruct server status", force = true })

    vim.api.nvim_create_user_command("MapStructRestart", function()
        M.restart(function(success, err)
            if success then
                log.info("Server restarted successfully")
                vim.notify("[MapStruct] Server restarted successfully", vim.log.levels.INFO)
            else
                vim.notify(
                    "[MapStruct] Failed to restart server" .. (err and (": " .. err) or ""),
                    vim.log.levels.ERROR
                )
            end
        end)
    end, { desc = "Restart MapStruct server", force = true })

    vim.api.nvim_create_user_command("MapStructStop", function()
        M.stop(function()
            log.info("Server stopped")
            vim.notify("[MapStruct] Server stopped", vim.log.levels.INFO)
        end)
    end, { desc = "Stop MapStruct server", force = true })

    vim.api.nvim_create_user_command("MapStructPing", function()
        M.ping(function(result, err)
            if err then
                vim.notify("[MapStruct] Ping failed: " .. err, vim.log.levels.ERROR)
            else
                log.info("Pong:", result)
                vim.notify("[MapStruct] Pong: " .. vim.inspect(result), vim.log.levels.INFO)
            end
        end)
    end, { desc = "Ping MapStruct server", force = true })

    vim.api.nvim_create_user_command("MapStructServerStart", function()
        if not state.initialized then
            vim.notify("[MapStruct] " .. (state.init_error or NOT_INITIALIZED), vim.log.levels.ERROR)
            return
        end

        -- A failed start shows its own notification (ensure_server_running): none here.
        ensure_server_running(function(success)
            if success then
                log.info("Server started successfully")
                vim.notify("[MapStruct] Server started successfully", vim.log.levels.INFO)
            end
        end, true)
    end, { desc = "Start MapStruct server", force = true })
end

--- Setup cleanup hooks for the MapStruct server and timers.
local function setup_cleanup_autocmd()
    if cleanup_augroup then
        return
    end

    cleanup_augroup = vim.api.nvim_create_augroup("MapStructCleanup", { clear = true })
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = cleanup_augroup,
        callback = function()
            context.stop_cleanup_timer()
            -- Synchronous: a deferred graceful stop would never run this late in the exit.
            server.terminate()
        end,
    })
end

--- Initialize the MapStruct module.
---@param opts? table
---@return boolean
function M.setup(opts)
    opts = config.merge(opts)
    -- Kept before the jar check: the references picker uses these options even without a server.
    config.options = opts

    -- Validate jar_path
    if not opts.jar_path then
        state.init_error = "jar_path is required in setup"
        vim.notify("[MapStruct] " .. state.init_error, vim.log.levels.ERROR)
        return false
    end

    -- Ensure jar exists
    local jar_path = vim.fn.expand(opts.jar_path)
    if vim.fn.filereadable(jar_path) ~= 1 then
        state.init_error = "jar_path not found: " .. jar_path
        vim.notify("[MapStruct] " .. state.init_error, vim.log.levels.ERROR)
        return false
    end

    -- Store configuration
    state.jar_path = jar_path
    state.use_jdtls_classpath = opts.use_jdtls_classpath ~= false -- default true
    state.opts = opts
    state.initialized = true
    state.init_error = nil
    state.last_start_failure = nil -- new options: the next request can start the server again
    ipc_client.configure(opts)

    -- Set log level if specified
    if opts.log_level then
        M.set_log_level(opts.log_level)
        log.info("MapStruct module initialized with log level:", opts.log_level)
    end

    log.info("MapStruct module initialized with opts:", vim.inspect(opts))

    -- Setup user commands
    setup_commands()

    -- Setup auto-cleanup on VimLeavePre
    setup_cleanup_autocmd()

    return true
end

--- Check if module is initialized.
--- The module does not initialize itself: `jar_path` has no default, so only the user's
--- `setup()` can do it. A request before that gets `state.init_error` or NOT_INITIALIZED.
---@return boolean
function M.is_initialized()
    return state.initialized
end

--- Ensure the server is running and connected, starting it if needed.
--- Callers arriving while a start is in flight are queued and answered together by that
--- start's outcome, so a burst of completion requests can neither spawn a second process
--- nor misreport a start that is merely still connecting as a failure.
--- Every start ends: its outcome resets the state and answers all waiters, also when the Java
--- process exits during the start, when a stop comes during the start, and when the start
--- itself raises an error. After a failed start, requests get its error for
--- START_RETRY_PAUSE_MS instead of a new start.
---@param callback fun(success: boolean, err?: string)
---@param force? boolean start now, also inside the pause after a failed start (the user's commands)
ensure_server_running = function(callback, force)
    if not state.initialized or not state.jar_path then
        callback(false, state.init_error or NOT_INITIALIZED)
        return
    end

    if server.is_running() and ipc_client.is_connected() then
        callback(true)
        return
    end

    if state.start_in_progress then
        log.debug("Server start in progress - queueing caller")
        table.insert(state.start_waiters, callback)
        return
    end

    local failure = state.last_start_failure
    if not force and failure and uv.now() - failure.at < START_RETRY_PAUSE_MS then
        log.debug("Server start failed a moment ago - no new start yet:", failure.err)
        callback(false, failure.err)
        return
    end

    if server.is_running() then
        -- Process alive but the IPC link is gone (heartbeat failure, socket read error). The
        -- server exits by itself once it sees EOF, but a fresh start must not race with that.
        log.warn("Server process alive without IPC connection - terminating it before restart")
        server.terminate()
    end

    -- If using jdtls classpath, wait for jdtls to be ready first
    if state.use_jdtls_classpath and not classpath_util.is_jdtls_ready() then
        log.warn("jdtls is not ready yet - cannot start server without complete classpath")
        callback(false, "jdtls is not ready")
        return
    end

    state.start_in_progress = true
    state.start_waiters = { callback }

    local finished = false

    --- End this start: reset the state, stop the spinner and answer every waiter. Runs one time.
    ---@param success boolean
    ---@param err? string
    local function finish_start(success, err)
        if finished then
            return
        end
        finished = true

        state.start_in_progress = false
        local waiters = state.start_waiters
        state.start_waiters = {}

        if success then
            state.last_start_failure = nil
            log.info("Server started successfully")
        else
            err = err or "unknown error"
            state.last_start_failure = { at = uv.now(), err = err }
            log.error("Failed to start server:", err)
            vim.notify(
                "[MapStruct] Failed to start server: " .. err .. " (see :checkhealth mapstruct)",
                vim.log.levels.ERROR
            )
        end
        -- The spinner itself can be the part that failed: it must not stop the answers.
        pcall(spinner.stop, success, success and "MapStruct started" or "MapStruct failed to start")

        for _, waiter in ipairs(waiters) do
            local ok, waiter_err = pcall(waiter, success, err)
            if not ok then
                log.error("A caller that waited for the server start failed:", waiter_err)
            end
        end
    end

    -- An error raised here (spinner, classpath lookup, job start) must end the start like a
    -- failed connect does. Without this, start_in_progress would stay set and every later
    -- caller would wait forever.
    local ok, start_err = pcall(function()
        spinner.start("🚀 " .. "Starting MapStruct Server...")
        server.start(state.jar_path, state.opts, finish_start)
    end)
    if not ok then
        -- Whatever the failed start left behind (a process without a connect in progress).
        pcall(server.terminate)
        finish_start(false, "error in the server start: " .. tostring(start_err))
    end
end

--- Whether an IPC error means that the connection to the server is gone.
---@param err any
---@return boolean
local function is_connection_lost(err)
    return type(err) == "string"
        and (
            err == "Not connected"
            or err == "timeout"
            or err == "Server cleanup"
            or err == "Server disconnected"
            or err:match("^Server exited") ~= nil
            or err:match("^Socket read error") ~= nil
            or err:match("^Heartbeat failed") ~= nil
        )
end

--- Run an IPC request after starting the server, retrying once after connection loss.
--- The callback gets the reason "server_unavailable" when the server does not run and could
--- not be started: the start has shown its own notification then.
---@param method string
---@param request_params table
---@param callback fun(result?: table, err?: string, reason?: string)
---@param is_cancelled? fun(): boolean the caller dropped this request: send nothing, call nothing
local function make_ipc_request(method, request_params, callback, is_cancelled)
    ---@return boolean
    local function cancelled()
        return is_cancelled ~= nil and is_cancelled() == true
    end

    -- Ensure server is running
    ensure_server_running(function(running, start_err)
        if cancelled() then
            return
        end

        if not running then
            log.error("Server is not running - cannot make request:", start_err)
            callback(nil, "Server is not running: " .. (start_err or "unknown error"), "server_unavailable")
            return
        end

        -- The process this request goes to. A failure only justifies terminating THAT process:
        -- a disconnect fails every pending request at once, and each of them must not kill
        -- whatever server has been started in the meantime.
        local job_id_at_send = server.get_job_id()

        -- Request from server
        ipc_client.request(method, request_params, function(result, err)
            if err then
                log.warn("Request failed:", err)

                -- If request failed, try to reconnect and retry once
                if is_connection_lost(err) then
                    log.info("Connection lost, attempting to restart server...")

                    -- Kill the process we were talking to (it may still be alive, e.g. after a
                    -- request timeout) so the replacement never coexists with it.
                    if job_id_at_send ~= nil and job_id_at_send == server.get_job_id() then
                        server.terminate()
                    end

                    -- Clear classpath cache to get fresh classpath on restart
                    if state.use_jdtls_classpath then
                        classpath_util.clear_cache()
                        log.info("Cleared classpath cache for server restart")
                    end

                    ensure_server_running(function(retry_running, retry_start_err)
                        if cancelled() then
                            return
                        end

                        if retry_running then
                            log.info("Server restarted, retrying request...")
                            ipc_client.request(method, request_params, function(retry_result, retry_err)
                                if retry_err then
                                    log.error("Retry failed:", retry_err)
                                    callback(nil, retry_err)
                                    return
                                end

                                callback(retry_result, nil)
                            end)
                        else
                            log.error("Failed to restart server:", retry_start_err)
                            callback(
                                nil,
                                "Failed to restart server: " .. (retry_start_err or "unknown error"),
                                "server_unavailable"
                            )
                        end
                    end)
                    return
                end

                callback(nil, err)
                return
            end

            -- Return result
            callback(result, nil)
        end)
    end)
end

--- Remove Java generic arguments from a type name for server class loading.
---@param type_name string|nil
---@return string|nil
local function erase_type_arguments(type_name)
    if type(type_name) ~= "string" then
        return type_name
    end

    local result = {}
    local generic_depth = 0

    for idx = 1, #type_name do
        local char = type_name:sub(idx, idx)
        if char == "<" then
            generic_depth = generic_depth + 1
        elseif char == ">" then
            generic_depth = math.max(generic_depth - 1, 0)
        elseif generic_depth == 0 then
            table.insert(result, char)
        end
    end

    return table.concat(result):gsub("%s+", "")
end

--- Return the root source parameter name used by a path expression.
---@param path_expression string|nil
---@return string|nil
local function get_path_root_source(path_expression)
    if type(path_expression) ~= "string" then
        return nil
    end

    return path_expression:match("^([%w_]+)%.")
end

--- Copy a source parameter for IPC, erasing generic type arguments.
--- Generics are always stripped: the server only uses the type string to load the
--- class via Class.forName/loadClass, which reject names like "java.util.Set<...>".
--- Reflection on collection item types uses the loaded Class, not this string, so the
--- generic arguments are never useful to the server and only break class loading.
---@param source table
---@return table
local function copy_source_for_ipc(source)
    return {
        name = source.name,
        type = erase_type_arguments(source.type),
    }
end

--- Narrow source parameters to the root path owner when possible.
---@param sources table[]
---@param path_expression string|nil
---@return table[]
local function prepare_sources_for_path(sources, path_expression)
    local root_source = get_path_root_source(path_expression)
    local prepared_sources = {}

    for _, source in ipairs(sources or {}) do
        if not root_source or source.name == root_source then
            table.insert(prepared_sources, copy_source_for_ipc(source))
        end
    end

    if #prepared_sources > 0 then
        return prepared_sources
    end

    for _, source in ipairs(sources or {}) do
        table.insert(prepared_sources, copy_source_for_ipc(source))
    end

    return prepared_sources
end

--- Remove an already-selected source parameter prefix from the path sent to the server.
---@param path_expression string|nil
---@param root_source string|nil
---@return string|nil
local function strip_path_root_source(path_expression, root_source)
    if type(path_expression) ~= "string" or not root_source then
        return path_expression
    end

    local prefix = root_source .. "."
    if vim.startswith(path_expression, prefix) then
        return path_expression:sub(#prefix + 1)
    end

    return path_expression
end

--- Prepare source parameters and path expression for source completion.
---@param sources table[]
---@param path_expression string|nil
---@return table[], string|nil
local function prepare_source_request_for_path(sources, path_expression)
    local root_source = get_path_root_source(path_expression)
    local prepared_sources = prepare_sources_for_path(sources, path_expression)

    if root_source and #prepared_sources == 1 and prepared_sources[1].name == root_source then
        return prepared_sources, strip_path_root_source(path_expression, root_source)
    end

    return prepared_sources, path_expression
end

--- Get completions for MapStruct @Mapping annotations.
--- The callback gets a third value, `reason`, when there is no result for an expected cause:
--- the `reason` of the context (for example "not_in_string", "not_in_mapping",
--- "jdtls_not_ready"), "not_initialized", or "server_unavailable" (the server does not run
--- and could not start). It is nil for a real failure, for example "Error exploring path".
---@param params? { bufnr?: integer, row?: integer, col?: integer, path_expression?: string, cancel_token?: { cancelled: boolean } }
---@param callback fun(result?: table, err?: string, reason?: string)
function M.get_completions(params, callback)
    if not state.initialized then
        callback(nil, state.init_error or NOT_INITIALIZED, "not_initialized")
        return
    end

    params = params or {}
    local bufnr = params.bufnr or vim.api.nvim_get_current_buf()
    local row = params.row or (vim.api.nvim_win_get_cursor(0)[1] - 1) -- 0-indexed
    local col = params.col or vim.api.nvim_win_get_cursor(0)[2] -- 0-indexed

    -- Optional cancellation token owned by the caller (e.g. the blink.cmp source): once
    -- flipped, we stop answering and stop scheduling retries for this request.
    local cancel_token = params.cancel_token

    ---@return boolean
    local function cancelled()
        return cancel_token ~= nil and cancel_token.cancelled == true
    end

    -- Extract completion context using Treesitter. Runs off the main loop: the
    -- resolver may warm its cache (wildcard FQN verification with jdtls) asynchronously
    -- before it can answer, and blocking here would advance blink's context id and
    -- strand its loading menu.
    local function on_context(completion_ctx_result)
        if cancelled() then
            return
        end

        if not completion_ctx_result.ok then
            -- Not in a valid MapStruct context
            local msg = completion_ctx_result.message or "Not in a valid MapStruct @Mapping context"

            -- Only show notification for jdtls_not_ready, others are expected (cursor not in right place).
            -- One time in an interval: while jdtls loads, each key in a mapping string comes here.
            if completion_ctx_result.reason == "jdtls_not_ready" then
                local now = uv.now()
                if
                    not last_jdtls_not_ready_notify
                    or now - last_jdtls_not_ready_notify >= JDTLS_NOT_READY_NOTIFY_INTERVAL_MS
                then
                    last_jdtls_not_ready_notify = now
                    vim.notify("[MapStruct] " .. msg, vim.log.levels.WARN)
                end
            end

            callback(nil, msg, completion_ctx_result.reason)
            return
        end

        local completion_ctx = completion_ctx_result.value
        local path_expression = params.path_expression
        if path_expression == nil then
            path_expression = completion_ctx.path_expression
        end

        -- Build request based on attribute type
        local request_params
        if completion_ctx.attribute_type == "target" then
            -- Target: navigate directly into the target class fields. The type arguments are
            -- erased as for the sources: the server loads the class by this name.
            request_params = {
                sources = { { name = "$target", type = erase_type_arguments(completion_ctx.class_name) } },
                pathExpression = path_expression,
                isEnum = completion_ctx.is_enum or false,
            }
        else
            -- Source: use new protocol with sources array
            local sources, source_path_expression =
                prepare_source_request_for_path(completion_ctx.sources, path_expression)
            request_params = {
                sources = sources,
                pathExpression = source_path_expression,
                isEnum = completion_ctx.is_enum or false,
            }
        end

        -- Make request using base request logic with retry on compilation errors:
        -- `path_retry_max_attempts` requests in total, with a delay that doubles between them.
        local max_attempts = state.opts.path_retry_max_attempts
        local retry_delay_ms = state.opts.path_retry_initial_delay_ms
        local attempt = 0

        --- Send the request; on "Error exploring path" send it again after a delay, up to `max_attempts`.
        local function make_request_with_retry()
            attempt = attempt + 1

            make_ipc_request("explore_path", request_params, function(result, err, reason)
                -- Request superseded or menu closed: drop the response, do not retry.
                if cancelled() then
                    log.debug("Path exploration cancelled, dropping response (attempt", attempt, ")")
                    return
                end

                if result then
                    -- Attach completion context to result for consumers
                    result.completion_ctx = completion_ctx
                    callback(result, err)
                    return
                end

                -- Check if this is a compilation/classpath error that might resolve with a retry
                if err and type(err) == "string" and err:match("Error exploring path") then
                    if attempt < max_attempts then
                        log.warn(
                            string.format(
                                "Path exploration failed (attempt %d/%d), retrying in %dms: %s",
                                attempt,
                                max_attempts,
                                retry_delay_ms,
                                err
                            )
                        )

                        -- Schedule retry with delay
                        vim.defer_fn(function()
                            if cancelled() then
                                log.debug("Path exploration cancelled, skipping retry", attempt + 1)
                                return
                            end
                            make_request_with_retry()
                        end, retry_delay_ms)

                        -- Increase delay for next retry (exponential backoff)
                        retry_delay_ms = retry_delay_ms * 2
                    else
                        -- All attempts used, return the error
                        log.error(string.format("Path exploration failed after %d attempts: %s", attempt, err))
                        vim.notify("[MapStruct] " .. err, vim.log.levels.ERROR)
                        callback(result, err)
                    end
                else
                    -- Other error, don't retry. A server that does not run has shown its own
                    -- notification at the failed start: none for each request here.
                    if err and reason ~= "server_unavailable" then
                        vim.notify("[MapStruct] " .. err, vim.log.levels.ERROR)
                    end
                    callback(result, err, reason)
                end
            end, cancelled)
        end

        make_request_with_retry()
    end

    context.get_completion_context_async(bufnr, row, col, on_context, { is_cancelled = cancelled })
end

--- Resolve source and target root types for the mapper method at a position.
---@param params? { bufnr?: integer, row?: integer, col?: integer }
---@param callback fun(result?: { method_name: string, sources: table[], target_type: string }, err?: string)
function M.get_method_types(params, callback)
    params = params or {}
    local bufnr = params.bufnr or vim.api.nvim_get_current_buf()
    local row = params.row or (vim.api.nvim_win_get_cursor(0)[1] - 1)
    local col = params.col or vim.api.nvim_win_get_cursor(0)[2]

    context.get_method_type_context_async(bufnr, row, col, function(result)
        if not result.ok then
            callback(nil, result.message or "Could not resolve mapper method types")
            return
        end
        callback(result.value, nil)
    end)
end

--- Resolve the Java type reached by a MapStruct property path.
---@param params { sources: table[], path_expression: string }
---@param callback fun(result?: { className: string, simpleName: string, packageName: string }, err?: string)
function M.resolve_path_type(params, callback)
    if not state.initialized then
        callback(nil, state.init_error or NOT_INITIALIZED)
        return
    end

    params = params or {}
    if type(params.sources) ~= "table" or #params.sources == 0 then
        callback(nil, "Missing required parameter: sources")
        return
    end
    if type(params.path_expression) ~= "string" then
        callback(nil, "Missing required parameter: path_expression")
        return
    end

    local sources, path_expression = prepare_source_request_for_path(params.sources, params.path_expression)
    make_ipc_request("explore_path", {
        sources = sources,
        pathExpression = path_expression,
        isEnum = false,
    }, function(result, err)
        if not result then
            callback(nil, err)
            return
        end
        if type(result.className) ~= "string" or result.className == "" then
            callback(nil, "MapStruct did not resolve a type for path: " .. params.path_expression)
            return
        end
        callback(result, nil)
    end)
end

--- Explore type source location.
---@param params? { typeName?: string }
---@param callback fun(result?: table, err?: string)
function M.explore_type_source(params, callback)
    if not state.initialized then
        callback(nil, state.init_error or NOT_INITIALIZED)
        return
    end

    params = params or {}
    local typeName = params.typeName

    if not typeName then
        callback(nil, "Missing required parameter: typeName")
        return
    end

    -- Build request
    local request_params = {
        typeName = typeName,
    }

    -- Make request using base request logic
    make_ipc_request("explore_type_source", request_params, callback)
end

--- Get context information at cursor position.
---@param params? { bufnr?: integer, row?: integer, col?: integer }
---@return table
function M.get_context(params)
    params = params or {}
    local bufnr = params.bufnr or vim.api.nvim_get_current_buf()
    local row = params.row or (vim.api.nvim_win_get_cursor(0)[1] - 1)
    local col = params.col or vim.api.nvim_win_get_cursor(0)[2]

    return context.get_completion_context(bufnr, row, col)
end

--- Get server status.
---@return table
function M.get_status()
    local status = server.get_status()
    local jdtls_ready = classpath_util.is_jdtls_ready()

    return {
        initialized = state.initialized,
        server_running = status.running,
        server_starting = status.starting,
        socket_path = status.socket_path,
        jar_path = status.jar_path,
        ipc_connected = status.ipc_status.connected,
        pending_requests = status.ipc_status.pending_requests or 0,
        jdtls_ready = jdtls_ready,
    }
end

--- Restart the server: graceful stop, then a start that honours callers queued meanwhile.
--- The new server gets the current classpath of jdtls, not the one that reef has cached: a
--- library that was added to the project is the usual reason for a restart.
---@param callback? fun(success: boolean, err?: string)
function M.restart(callback)
    log.info("Restarting server...")
    vim.notify("[MapStruct] Restarting server...", vim.log.levels.INFO)
    server.stop(function()
        vim.defer_fn(function()
            if state.use_jdtls_classpath then
                classpath_util.clear_cache()
                log.info("Cleared classpath cache for server restart")
            end
            ensure_server_running(function(success, err)
                if callback then
                    callback(success, err)
                end
            end, true)
        end, 500)
    end)
end

--- Stop the server.
---@param callback? fun()
function M.stop(callback)
    server.stop(function()
        if callback then
            callback()
        end
    end)
end

--- Ping the server.
---@param callback? fun(result?: table, err?: string)
function M.ping(callback)
    if not ipc_client.is_connected() then
        if callback then
            callback(nil, "Not connected")
        end
        return
    end

    ipc_client.request("ping", {}, function(result, err)
        if callback then
            callback(result, err)
        end
    end)
end

--- Check if cursor is in a valid MapStruct context.
---@param params? { bufnr?: integer, row?: integer, col?: integer }
---@return boolean
function M.is_in_mapping_context(params)
    local ctx = M.get_context(params)
    return ctx.ok == true
end

--- Whether a Java class name matches one of the `mapper_file_patterns` option (Lua patterns).
---@param class_name string
---@return boolean
local function matches_mapper_file_patterns(class_name)
    for _, pattern in ipairs(config.get().mapper_file_patterns or {}) do
        if class_name:find(pattern) then
            return true
        end
    end
    return false
end

--- Check whether the buffer is a Java mapper file: its class name matches the
--- `mapper_file_patterns` option.
---@param bufnr? integer
---@return boolean
function M.is_mapper_file(bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local filetype = vim.bo[bufnr].filetype
    if filetype ~= "java" then
        return false
    end

    local name = vim.api.nvim_buf_get_name(bufnr)

    -- jdtls library buffers use a jdt:// URI whose tail ends in ".class" (so the plain
    -- ".java$" check below fails). The type name is the last segment of the path part, before
    -- the query: "<Type>.java" with attached sources, "<Type>.class" without. This makes mapper
    -- navigation work inside decompiled/attached library sources, e.g.
    -- jdt://contents/lib-1.0.jar/com.acme.mapper/SomeMapper.java?=project/...SomeMapper.class
    -- Only that segment is read: a jar or package name can also contain ".java".
    if vim.startswith(name, "jdt://") then
        local path = name:match("^[^?]*")
        local type_name = path:match("([%w_%$]+)%.java$") or path:match("([%w_%$]+)%.class$")
        if not type_name then
            return false
        end
        return matches_mapper_file_patterns(type_name)
    end

    local filename = vim.fn.fnamemodify(name, ":t")
    local class_name = filename:match("^(.+)%.java$")
    return class_name ~= nil and matches_mapper_file_patterns(class_name)
end

--- Check whether MapStruct path go-to-definition should handle the current cursor.
---@param params? { bufnr?: integer, row?: integer, col?: integer }
---@return boolean
function M.can_goto_path_definition(params)
    local path_goto = require("mapstruct.path_item_goto")
    return path_goto.can_goto_path_item_definition(params)
end

--- Go to definition of a field/method in a MapStruct path.
---@param opts GoToMapStructOptions|nil of options
function M.goto_path_definition(opts)
    local path_goto = require("mapstruct.path_item_goto")
    path_goto.goto_path_item_definitions(opts)
end

setup_commands()

return M
