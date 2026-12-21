local helper = require("reef.spec_helper")

describe("mapstruct server orchestration", function()
    local mapstruct
    local fake_server, ipc, env, notifications

    local function noop() end

    local stubbed_modules = {
        "reef.log",
        "reef.ui.spinner",
        "mapstruct.context",
        "reef.java.classpath",
        "mapstruct.server",
        "mapstruct.ipc_client",
        "mapstruct.config",
        "mapstruct",
    }

    before_each(function()
        local vim_double = helper.reset_vim()

        -- What each test controls: the clock (ms), an error of the spinner, the answer of the context.
        -- `starts_at_cache_clear`: for each clear of the classpath cache, the server starts before it.
        env = { now = 1000, spinner_error = nil, ctx_result = nil, ctx_opts = nil, starts_at_cache_clear = {} }
        vim_double.uv.now = function()
            return env.now
        end
        notifications = {}
        vim_double.notify = function(message, level)
            table.insert(notifications, { message = message, level = level })
        end

        local logger = { debug = noop, info = noop, warn = noop, error = noop, set_level = noop }
        helper.stub_module("reef.log", {
            new = function()
                return logger
            end,
            level_to_number = function(level)
                return level
            end,
            level_to_string = function()
                return "WARN"
            end,
        })
        helper.stub_module("reef.ui.spinner", {
            start = function()
                if env.spinner_error then
                    error(env.spinner_error)
                end
            end,
            stop = noop,
        })
        helper.stub_module("mapstruct.context", {
            set_log_level = noop,
            stop_cleanup_timer = noop,
            get_completion_context_async = function(_, _, _, callback, opts)
                env.ctx_opts = opts
                callback(env.ctx_result)
            end,
        })
        helper.stub_module("reef.java.classpath", {
            is_jdtls_ready = function()
                return true
            end,
            clear_cache = function()
                table.insert(env.starts_at_cache_clear, fake_server.start_calls)
            end,
            set_log_level = noop,
        })

        ipc = { connected = false, requests = {} }
        helper.stub_module("mapstruct.ipc_client", {
            set_log_level = noop,
            configure = noop,
            is_connected = function()
                return ipc.connected
            end,
            get_status = function()
                return { connected = ipc.connected, pending_requests = 0 }
            end,
            request = function(method, params, callback)
                table.insert(ipc.requests, { method = method, params = params, callback = callback })
            end,
        })

        fake_server = { job_id = nil, next_job = 0, start_calls = 0, terminate_calls = 0, pending_start = nil }
        helper.stub_module("mapstruct.server", {
            set_log_level = noop,
            is_running = function()
                return fake_server.job_id ~= nil
            end,
            get_job_id = function()
                return fake_server.job_id
            end,
            get_status = function()
                return {
                    running = fake_server.job_id ~= nil,
                    starting = fake_server.pending_start ~= nil,
                    ipc_status = { connected = ipc.connected, pending_requests = 0 },
                }
            end,
            start = function(_, _, callback)
                fake_server.start_calls = fake_server.start_calls + 1
                fake_server.next_job = fake_server.next_job + 1
                fake_server.job_id = fake_server.next_job
                fake_server.pending_start = callback
            end,
            terminate = function()
                fake_server.terminate_calls = fake_server.terminate_calls + 1
                fake_server.job_id = nil
                ipc.connected = false
            end,
            stop = function(callback)
                fake_server.job_id = nil
                ipc.connected = false
                if callback then
                    callback(true)
                end
            end,
            get_socket_path = function()
                return "/tmp/test.sock"
            end,
        })

        vim_double.fn.filereadable = function()
            return 1
        end
        vim_double.fn.expand = function(path)
            return path
        end
        vim_double.api.nvim_create_augroup = function()
            return 1
        end
        vim_double.api.nvim_create_autocmd = noop
        vim_double.defer_fn = function(fn)
            fn()
        end

        helper.reload("mapstruct.config")
        mapstruct = helper.reload("mapstruct")
        assert.is_true(mapstruct.setup({ jar_path = "/jar" }))
    end)

    after_each(function()
        helper.clear_stub_modules(stubbed_modules)
    end)

    --- Complete the in-flight server start with the given outcome.
    ---@param success boolean
    local function finish_start(success)
        local callback = fake_server.pending_start
        fake_server.pending_start = nil
        ipc.connected = success
        if not success then
            fake_server.job_id = nil -- the real server module terminates the process of a failed start
        end
        callback(success, success and "/tmp/test.sock" or "boom")
    end

    --- Issue an explore_type_source request and collect its outcome.
    ---@param results table
    local function explore(results)
        mapstruct.explore_type_source({ typeName = "a.A" }, function(result, err)
            table.insert(results, { result = result, err = err })
        end)
    end

    --- Issue a completion request and collect its outcome.
    ---@param results table
    ---@param cancel_token? { cancelled: boolean }
    local function complete(results, cancel_token)
        mapstruct.get_completions(
            { bufnr = 1, row = 0, col = 0, cancel_token = cancel_token },
            function(result, err, reason)
                table.insert(results, { result = result, err = err, reason = reason })
            end
        )
    end

    --- Return the number of notifications whose text contains `text`.
    ---@param text string
    ---@return integer
    local function notified(text)
        local count = 0
        for _, notification in ipairs(notifications) do
            if notification.message:find(text, 1, true) then
                count = count + 1
            end
        end
        return count
    end

    --- A context answer for a source attribute with one source parameter.
    ---@return table
    local function source_context()
        return {
            ok = true,
            value = {
                attribute_type = "source",
                path_expression = "order.",
                sources = { { name = "order", type = "com.x.Order" } },
            },
        }
    end

    it("starts the server once for concurrent callers and answers them all", function()
        -- given
        local results = {}

        -- when: two requests arrive while the server is down
        explore(results)
        explore(results)

        -- then: a single start, nothing sent yet
        assert.are.equal(1, fake_server.start_calls)
        assert.are.equal(0, #ipc.requests)

        -- when: the start completes
        finish_start(true)

        -- then: both requests go out and both callers are answered
        assert.are.equal(2, #ipc.requests)
        for _, request in ipairs(ipc.requests) do
            request.callback({ sourcePath = "/p" }, nil)
        end
        assert.are.equal(2, #results)
        assert.are.same({ sourcePath = "/p" }, results[1].result)
        assert.are.same({ sourcePath = "/p" }, results[2].result)
    end)

    it("reports a failed start to every queued caller, with one notification", function()
        -- given
        local results = {}
        explore(results)
        explore(results)

        -- when
        finish_start(false)

        -- then
        assert.are.equal(1, fake_server.start_calls)
        assert.are.equal(2, #results)
        assert.are.equal("Server is not running: boom", results[1].err)
        assert.are.equal("Server is not running: boom", results[2].err)
        assert.are.equal(1, notified("Failed to start server: boom (see :checkhealth mapstruct)"))
    end)

    it("does not start again in the pause after a failed start, and starts again after it", function()
        -- given: a start that failed
        local results = {}
        explore(results)
        finish_start(false)

        -- when: more requests come in the pause
        env.now = env.now + 9999
        explore(results)
        explore(results)

        -- then: they get the error of the failed start, with no new process and no new notification
        assert.are.equal(1, fake_server.start_calls)
        assert.are.equal(3, #results)
        assert.are.equal("Server is not running: boom", results[3].err)
        assert.are.equal(1, notified("Failed to start server"))

        -- when: the pause is over
        env.now = env.now + 1
        explore(results)

        -- then: a new start
        assert.are.equal(2, fake_server.start_calls)
    end)

    it("starts in the pause when the user asks for a restart", function()
        -- given: a start that failed a moment ago
        local results = {}
        explore(results)
        finish_start(false)
        local outcome = {}

        -- when
        mapstruct.restart(function(success, err)
            outcome = { success = success, err = err }
        end)
        finish_start(true)

        -- then
        assert.are.equal(2, fake_server.start_calls)
        assert.is_true(outcome.success)
    end)

    it("clears the classpath cache before the start of a restart", function()
        -- given: a running server, started with the classpath of that time
        explore({})
        finish_start(true)
        assert.are.same({}, env.starts_at_cache_clear)

        -- when: a library was added to the project, and the user restarts the server
        mapstruct.restart()

        -- then: the cache is cleared one time, before the second start reads the classpath
        assert.are.same({ 1 }, env.starts_at_cache_clear)
        assert.are.equal(2, fake_server.start_calls)
    end)

    it("ends the start and answers the callers when the start raises an error", function()
        -- given
        env.spinner_error = "spinner broke"
        local results = {}

        -- when: the error comes before the server module is called
        explore(results)
        explore(results)

        -- then: both callers have their answer, and nothing waits for a start that never ends
        assert.are.equal(2, #results)
        assert.matches("error in the server start", results[1].err)
        assert.matches("spinner broke", results[1].err)
        assert.are.equal(0, fake_server.start_calls)
        assert.are.equal(1, notified("Failed to start server"))

        -- when: the cause is gone and the pause is over
        env.spinner_error = nil
        env.now = env.now + 10000
        explore(results)

        -- then: the next request starts the server
        assert.are.equal(1, fake_server.start_calls)
        finish_start(true)
        assert.are.equal(1, #ipc.requests)
    end)

    it("refuses to start when setup failed, and tells why", function()
        -- given: setup fails because the jar is missing
        helper.clear_stub_modules("mapstruct")
        _G.vim.fn.filereadable = function()
            return 0
        end
        local uninitialized = require("mapstruct")
        assert.is_false(uninitialized.setup({ jar_path = "/missing.jar" }))
        local outcome = {}

        -- when
        uninitialized.restart(function(success, err)
            outcome = { success = success, err = err }
        end)

        -- then: no process is spawned and the caller learns why
        assert.is_false(outcome.success)
        assert.are.equal("jar_path not found: /missing.jar", outcome.err)
        assert.are.equal(0, fake_server.start_calls)
    end)

    it("does not run setup again for a request after a failed setup", function()
        -- given: setup fails because the jar is missing; the options are the user's
        helper.clear_stub_modules("mapstruct")
        _G.vim.fn.filereadable = function()
            return 0
        end
        local uninitialized = require("mapstruct")
        assert.is_false(
            uninitialized.setup({ jar_path = "/missing.jar", mapper_file_patterns = { "Mapper", "Builder" } })
        )
        notifications = {}
        local results = {}

        -- when: completion requests arrive
        for _ = 1, 3 do
            uninitialized.get_completions({ bufnr = 1, row = 0, col = 0 }, function(result, err, reason)
                table.insert(results, { result = result, err = err, reason = reason })
            end)
        end

        -- then: each gets the error of the setup, with no notification, and the options stay
        assert.are.equal(3, #results)
        assert.are.equal("jar_path not found: /missing.jar", results[1].err)
        assert.are.equal("not_initialized", results[1].reason)
        assert.are.equal(0, #notifications)
        assert.are.same({ "Mapper", "Builder" }, require("mapstruct.config").get().mapper_file_patterns)
    end)

    it("terminates the failed process once and restarts once when several requests lose the connection", function()
        -- given: two requests in flight on job 1
        local results = {}
        explore(results)
        finish_start(true)
        explore(results)
        assert.are.equal(2, #ipc.requests)

        -- when: both fail together (a disconnect fails every pending request)
        ipc.requests[1].callback(nil, "timeout")
        ipc.requests[2].callback(nil, "timeout")

        -- then: the old process is killed once and exactly one replacement is started
        assert.are.equal(1, fake_server.terminate_calls)
        assert.are.equal(2, fake_server.start_calls)
        assert.are.equal(2, #ipc.requests)

        -- when: the replacement comes up
        finish_start(true)

        -- then: both requests are retried on it
        assert.are.equal(4, #ipc.requests)
        assert.are.equal(0, #results)
    end)

    it("restarts the server for a request that fails because the process exited", function()
        -- given: a request in flight
        local results = {}
        explore(results)
        finish_start(true)

        -- when: the process exits (the error text of the server module for its pending requests)
        fake_server.job_id = nil
        ipc.connected = false
        ipc.requests[1].callback(nil, "Server exited with code 1")

        -- then: a new start, and the request goes out again
        assert.are.equal(2, fake_server.start_calls)
        finish_start(true)
        assert.are.equal(2, #ipc.requests)
    end)

    describe("get_completions", function()
        it("gives the reason of the context to the caller, without a notification", function()
            -- given
            env.ctx_result = { ok = false, reason = "not_in_mapping", message = "Not in a mapping" }
            local results = {}

            -- when
            complete(results)

            -- then
            assert.are.same({ err = "Not in a mapping", reason = "not_in_mapping" }, results[1])
            assert.are.equal(0, #notifications)
            assert.are.equal(0, fake_server.start_calls)
        end)

        it("shows the jdtls warning one time in its interval", function()
            -- given
            env.ctx_result = { ok = false, reason = "jdtls_not_ready", message = "JDTLS is still initializing" }
            local results = {}

            -- when: the user types while jdtls loads
            for _ = 1, 5 do
                complete(results)
            end

            -- then
            assert.are.equal(5, #results)
            assert.are.equal("jdtls_not_ready", results[5].reason)
            assert.are.equal(1, notified("JDTLS is still initializing"))

            -- when: the interval is over
            env.now = env.now + 10000
            complete(results)

            -- then
            assert.are.equal(2, notified("JDTLS is still initializing"))
        end)

        it("sends the request path_retry_max_attempts times for an error of the path", function()
            -- given
            env.ctx_result = source_context()
            local results = {}
            complete(results)
            finish_start(true)

            -- when: the server cannot resolve the path, each time
            local sent = 0
            while ipc.requests[sent + 1] do
                sent = sent + 1
                ipc.requests[sent].callback(nil, "Error exploring path: Class not found: com.x.Order")
            end

            -- then: 3 requests in total, then the error with one notification and no reason
            assert.are.equal(3, sent)
            assert.are.equal(1, #results)
            assert.matches("Error exploring path", results[1].err)
            assert.is_nil(results[1].reason)
            assert.are.equal(1, notified("Error exploring path"))
        end)

        it("sends the target type without its type arguments", function()
            -- given
            env.ctx_result = {
                ok = true,
                value = { attribute_type = "target", class_name = "com.x.Wrapper<com.x.Dto>", path_expression = "" },
            }

            -- when
            complete({})
            finish_start(true)

            -- then
            assert.are.equal("explore_path", ipc.requests[1].method)
            assert.are.same({ { name = "$target", type = "com.x.Wrapper" } }, ipc.requests[1].params.sources)
        end)

        it("sends nothing and calls nothing for a request that was cancelled during the start", function()
            -- given
            env.ctx_result = source_context()
            local token = { cancelled = false }
            local results = {}
            complete(results, token)
            assert.is_false(env.ctx_opts.is_cancelled())

            -- when: the caller drops the request while the server starts
            token.cancelled = true
            finish_start(true)

            -- then
            assert.is_true(env.ctx_opts.is_cancelled())
            assert.are.equal(0, #ipc.requests)
            assert.are.equal(0, #results)
        end)

        it("gives the reason server_unavailable and no second notification when the start fails", function()
            -- given
            env.ctx_result = source_context()
            local results = {}
            complete(results)

            -- when
            finish_start(false)

            -- then: the failed start has its one notification; the request adds none
            assert.are.equal("Server is not running: boom", results[1].err)
            assert.are.equal("server_unavailable", results[1].reason)
            assert.are.equal(1, #notifications)
        end)
    end)
end)
