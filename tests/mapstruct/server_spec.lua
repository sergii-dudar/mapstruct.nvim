local helper = require("reef.spec_helper")

describe("mapstruct.server", function()
    local server
    local jobs, deferred, ipc

    local function noop() end

    before_each(function()
        local vim_double = helper.reset_vim()

        local logger = { debug = noop, info = noop, warn = noop, error = noop, set_level = noop }
        helper.stub_module("reef.log", {
            new = function()
                return logger
            end,
            level_to_string = function()
                return "WARN"
            end,
            level_to_number = function(level)
                return level
            end,
        })
        helper.stub_module("reef.java.classpath", {
            get_classpath = function()
                return nil
            end,
            set_log_level = noop,
        })

        ipc = {
            connect_calls = 0,
            disconnect_calls = 0,
            connected = false,
            connect_succeeds = true,
            hold_connect = false, -- true: the connect waits, and only disconnect() answers it
            pending_connect = nil,
            scheduled = {}, -- answers that the real client gives on a later tick
        }
        ipc.connect = function(_, callback)
            ipc.connect_calls = ipc.connect_calls + 1
            if ipc.hold_connect then
                ipc.pending_connect = callback
                return true
            end
            ipc.connected = ipc.connect_succeeds
            if callback then
                callback(ipc.connect_succeeds, ipc.connect_succeeds and nil or "Could not connect")
            end
            return true
        end
        ipc.disconnect = function(reason)
            ipc.disconnect_calls = ipc.disconnect_calls + 1
            ipc.disconnect_reason = reason
            ipc.connected = false
            -- As the real client: a connect in progress gets its failure, on a later tick.
            local pending = ipc.pending_connect
            ipc.pending_connect = nil
            if pending then
                table.insert(ipc.scheduled, function()
                    pending(false, reason)
                end)
            end
        end
        ipc.is_connected = function()
            return ipc.connected
        end
        ipc.get_status = function()
            return { connected = ipc.connected, pending_requests = 0 }
        end
        ipc.request = function(_, _, callback)
            if callback then
                callback({}, nil)
            end
        end
        ipc.configure = noop
        ipc.set_log_level = noop
        helper.stub_module("mapstruct.ipc_client", ipc)

        jobs = { next_id = 0, started = {}, stopped = {} }
        vim_double.fn.jobstart = function(cmd, opts)
            jobs.next_id = jobs.next_id + 1
            jobs.started[jobs.next_id] = { cmd = cmd, opts = opts }
            return jobs.next_id
        end
        vim_double.fn.jobstop = function(job_id)
            -- Record what the module still tracked at kill time.
            table.insert(jobs.stopped, { job_id = job_id, tracked = server.get_job_id() })
            return 1
        end
        vim_double.fn.getpid = function()
            return 4242
        end
        vim_double.fn.expand = function(path)
            return path
        end
        deferred = {}
        vim_double.defer_fn = function(fn, ms)
            table.insert(deferred, { fn = fn, ms = ms })
        end

        helper.reload("mapstruct.config")
        server = helper.reload("mapstruct.server")
    end)

    after_each(function()
        helper.clear_stub_modules({
            "reef.log",
            "reef.java.classpath",
            "mapstruct.ipc_client",
            "mapstruct.config",
            "mapstruct.server",
        })
    end)

    --- Start a server and run its deferred connect step; returns the job id.
    ---@return integer
    local function start_server()
        server.start("/jar", {}, noop)
        local connect_step = table.remove(deferred, 1)
        connect_step.fn()
        return jobs.next_id
    end

    it("ignores on_exit of a superseded job", function()
        -- given: job 1 was terminated and replaced by job 2
        local first = start_server()
        server.terminate()
        local second = start_server()
        local disconnects_before = ipc.disconnect_calls

        -- when: the old process finally exits
        jobs.started[first].opts.on_exit(first, 143, "exit")

        -- then: the replacement is untouched
        assert.are.equal(second, server.get_job_id())
        assert.is_true(server.is_running())
        assert.are.equal(disconnects_before, ipc.disconnect_calls)
    end)

    it("cleans up when the current job exits", function()
        -- given
        local job = start_server()

        -- when
        jobs.started[job].opts.on_exit(job, 1, "exit")

        -- then
        assert.is_nil(server.get_job_id())
        assert.is_false(server.is_running())
        assert.is_true(ipc.disconnect_calls >= 1)
    end)

    it("terminate clears the tracked job before killing the process", function()
        -- given
        local job = start_server()

        -- when
        server.terminate()

        -- then: jobstop saw no tracked job, so the pending on_exit is a no-op
        assert.are.same({ { job_id = job, tracked = nil } }, jobs.stopped)
        assert.is_nil(server.get_job_id())
        assert.is_false(server.is_running())
    end)

    it("terminates the process when the connect attempt fails", function()
        -- given
        ipc.connect_succeeds = false
        local outcome = nil

        -- when
        server.start("/jar", {}, function(success, err)
            outcome = { success = success, err = err }
        end)
        local job = jobs.next_id
        table.remove(deferred, 1).fn()

        -- then: the caller learns of the failure and no orphan is left behind
        assert.is_false(outcome.success)
        assert.are.equal("Could not connect", outcome.err)
        assert.are.same({ { job_id = job, tracked = nil } }, jobs.stopped)
        assert.is_false(server.is_running())
        assert.is_false(server.get_status().starting)
    end)

    it("reports a failed start when the process exits before the connect is done", function()
        -- given: a start whose connect still waits for the socket
        ipc.hold_connect = true
        local outcome = nil
        server.start("/jar", {}, function(success, err)
            outcome = { success = success, err = err }
        end)
        local job = jobs.next_id
        table.remove(deferred, 1).fn()
        assert.is_nil(outcome)

        -- when: the Java process exits (for example with a Java version that is too old)
        jobs.started[job].opts.on_exit(job, 1, "exit")
        for _, answer in ipairs(ipc.scheduled) do
            answer()
        end

        -- then: the caller gets the failure with its cause, and there is no process to stop
        assert.is_false(outcome.success)
        assert.are.equal("the server process ended during the start (Server exited with code 1)", outcome.err)
        assert.are.equal("Server exited with code 1", ipc.disconnect_reason)
        assert.are.same({}, jobs.stopped)
        assert.is_false(server.is_running())
        assert.is_false(server.get_status().starting)
    end)

    it("reports a failed start when the process is gone before the connect starts", function()
        -- given
        local outcome = nil
        server.start("/jar", {}, function(success, err)
            outcome = { success = success, err = err }
        end)
        local job = jobs.next_id

        -- when: the process exits before the deferred connect step runs
        jobs.started[job].opts.on_exit(job, 1, "exit")
        table.remove(deferred, 1).fn()

        -- then: no connect attempt to a socket that will never come
        assert.is_false(outcome.success)
        assert.are.equal("Server process ended during the start", outcome.err)
        assert.are.equal(0, ipc.connect_calls)
    end)

    it("reports a failed start when a stop comes during the start", function()
        -- given: a start whose connect still waits
        ipc.hold_connect = true
        local outcome = nil
        server.start("/jar", {}, function(success, err)
            outcome = { success = success, err = err }
        end)
        local job = jobs.next_id
        table.remove(deferred, 1).fn()

        -- when
        server.terminate()
        for _, answer in ipairs(ipc.scheduled) do
            answer()
        end

        -- then: the start ends, and the process was stopped one time only
        assert.is_false(outcome.success)
        assert.matches("ended during the start", outcome.err)
        assert.are.same({ { job_id = job, tracked = nil } }, jobs.stopped)
    end)

    it("stop only force-stops the job it was asked to stop", function()
        -- given: stop was requested, then the process exited on its own and was replaced
        local first = start_server()
        server.stop(noop)
        local force_stop = table.remove(deferred, 1)
        jobs.started[first].opts.on_exit(first, 0, "exit")
        local second = start_server()

        -- when: the deferred force-stop fires
        force_stop.fn()

        -- then: the replacement survives
        assert.are.same({}, jobs.stopped)
        assert.are.equal(second, server.get_job_id())
    end)
end)
