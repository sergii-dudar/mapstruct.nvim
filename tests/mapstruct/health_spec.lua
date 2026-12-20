local helper = require("reef.spec_helper")

local STUBS = {
    "reef.log",
    "snacks",
    "blink.cmp",
    "goto-preview",
    "reef.java.classpath",
    "mapstruct",
    "mapstruct.server",
    "mapstruct.config",
    "mapstruct.health",
}

describe("mapstruct.health", function()
    local health, config, env, reports

    --- Return true when a report of this kind contains the text.
    ---@param kind string
    ---@param text string
    ---@return boolean
    local function has(kind, text)
        for _, report in ipairs(reports) do
            if report.kind == kind and report.msg:find(text, 1, true) then
                return true
            end
        end
        return false
    end

    --- Return the number of reports of this kind.
    ---@param kind string
    ---@return integer
    local function count(kind)
        local n = 0
        for _, report in ipairs(reports) do
            if report.kind == kind then
                n = n + 1
            end
        end
        return n
    end

    before_each(function()
        local vim_double = helper.reset_vim()

        reports = {}
        vim_double.health = {}
        for _, kind in ipairs({ "start", "ok", "info", "warn", "error" }) do
            vim_double.health[kind] = function(msg)
                table.insert(reports, { kind = kind, msg = msg })
            end
        end

        -- A healthy setup: each test changes only what it checks.
        env = {
            parser = true,
            executables = { java = 1 },
            readable = 1,
            java_stderr = 'openjdk version "25.0.4" 2025-07-15',
            java_code = 0,
            system_error = nil, -- a text: vim.system raises it
            clients = { { root_dir = "/project", attached_buffers = { [7] = true } } },
            jdtls_ready = true,
            status = {
                running = true,
                starting = false,
                socket_path = "/tmp/s.sock",
                ipc_status = { connected = true },
            },
            ping_answers = true,
            ping_error = nil, -- a text: the ping answers with this error
            pings = 0,
        }
        vim_double.treesitter = {
            language = {
                add = function()
                    if env.parser then
                        return true
                    end
                    return nil, "no parser for java"
                end,
            },
        }
        vim_double.fn.executable = function(cmd)
            return env.executables[cmd] or 0
        end
        vim_double.fn.filereadable = function()
            return env.readable
        end
        vim_double.fn.expand = function(path)
            return path
        end
        vim_double.system = function(cmd)
            env.system_cmd = cmd
            if env.system_error then
                error(env.system_error)
            end
            return {
                wait = function()
                    return { code = env.java_code, stdout = "", stderr = env.java_stderr }
                end,
            }
        end
        vim_double.lsp.get_clients = function()
            return env.clients
        end
        vim_double.wait = function(_, condition)
            return condition()
        end

        helper.stub_module("reef.log", {})
        helper.stub_module("snacks", {})
        helper.stub_module("blink.cmp", {})
        helper.stub_module("goto-preview", {})
        helper.stub_module("reef.java.classpath", {
            is_jdtls_ready = function(bufnr)
                env.ready_bufnr = bufnr
                return env.jdtls_ready
            end,
        })
        helper.stub_module("mapstruct.server", {
            get_status = function()
                return env.status
            end,
        })
        helper.stub_module("mapstruct", {
            ping = function(callback)
                env.pings = env.pings + 1
                if env.ping_answers then
                    callback(env.ping_error == nil and {} or nil, env.ping_error)
                end
            end,
        })

        config = helper.reload("mapstruct.config")
        config.options = config.merge({ jar_path = "/jars/mapstruct-path-explorer.jar" })
        health = helper.reload("mapstruct.health")
    end)

    after_each(function()
        helper.clear_stub_modules(STUBS)
    end)

    it("reports no problem for a healthy setup and shows the ping time", function()
        -- when
        health.check()

        -- then
        assert.are.equal(0, count("error"))
        assert.are.equal(0, count("warn"))
        assert.is_true(has("ok", "jar_path: /jars/mapstruct-path-explorer.jar"))
        assert.is_true(has("ok", "java: Java 25"))
        assert.is_true(has("ok", "jdtls (/project): ready"))
        assert.are.equal(7, env.ready_bufnr) -- a buffer of the client, not the health buffer
        assert.is_true(has("ok", "running, socket: /tmp/s.sock"))
        assert.are.equal(1, env.pings)
        local ping_line = false
        for _, report in ipairs(reports) do
            ping_line = ping_line or (report.kind == "ok" and report.msg:match("^ping: %d+%.%d ms$") ~= nil)
        end
        assert.is_true(ping_line)
    end)

    it("skips the jdtls and server checks when a required plugin is missing", function()
        -- given
        package.loaded["snacks"] = nil

        -- when
        health.check()

        -- then
        assert.is_true(has("error", "folke/snacks.nvim is missing (required)"))
        assert.is_true(has("info", "not checked: install the required plugins first"))
        assert.is_nil(env.ready_bufnr)
        assert.are.equal(0, env.pings)
    end)

    it("warns for a missing optional plugin and reports a missing Java parser", function()
        -- given
        package.loaded["goto-preview"] = nil
        env.parser = false

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "rmagatti/goto-preview is missing (optional"))
        assert.is_true(has("error", "Java Treesitter parser is missing"))
    end)

    it("checks the defaults when setup() was not called", function()
        -- given
        config.options = nil

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "setup() was not called"))
        assert.is_true(has("error", "jar_path is not set (required)"))
    end)

    it("reports a jar that is not readable, with the install script", function()
        -- given
        env.readable = 0

        -- when
        health.check()

        -- then
        assert.is_true(has("error", "jar_path not found: /jars/mapstruct-path-explorer.jar"))
        assert.is_true(has("error", "install_mapstruct_path_explorer_server.sh"))
    end)

    it("reports a Java version below 25, also in the old 1.x format", function()
        -- given
        env.java_stderr = 'java version "1.8.0_402"'

        -- when
        health.check()

        -- then
        assert.are.same({ "java", "-version" }, env.system_cmd)
        assert.is_true(has("error", "java is Java 8: the server needs Java 25 or later"))
    end)

    it("reports a java_cmd that is not executable", function()
        -- given
        env.executables = {}

        -- when
        health.check()

        -- then
        assert.is_true(has("error", "java_cmd is not executable: java"))
        assert.is_nil(env.system_cmd)
    end)

    it("warns when java -version exits with an error code", function()
        -- given
        env.java_code = 1

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "cannot read the Java version of java: exit code 1"))
        assert.is_false(has("ok", "java: Java"))
    end)

    it("warns when the output of java -version has no version", function()
        -- given
        env.java_stderr = "Unrecognized option"

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "cannot read the Java version of java: unknown output of -version"))
    end)

    it("warns with the error text when the Java command cannot be run", function()
        -- given
        env.system_error = "spawn failed"

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "cannot read the Java version of java: "))
        assert.is_true(has("warn", "spawn failed"))
        assert.is_true(has("ok", "jdtls (/project): ready")) -- the check goes on
    end)

    it("pings a connected server while its starting flag is still set", function()
        -- given
        env.status.starting = true

        -- when
        health.check()

        -- then
        assert.is_true(has("ok", "running, socket: /tmp/s.sock"))
        assert.is_false(has("info", "starting"))
        assert.are.equal(1, env.pings)
    end)

    it("warns when the ping gets no answer", function()
        -- given
        env.ping_answers = false

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "ping failed: no answer in 1000 ms"))
    end)

    it("does not start or ping a server that does not run", function()
        -- given
        env.status = { running = false, starting = false, ipc_status = { connected = false } }

        -- when
        health.check()

        -- then
        assert.is_true(has("info", "not running: it starts at the first completion"))
        assert.are.equal(0, env.pings)
    end)

    it("reports a server that starts and is not connected yet, without a ping", function()
        -- given
        env.status =
            { running = true, starting = true, socket_path = "/tmp/s.sock", ipc_status = { connected = false } }

        -- when
        health.check()

        -- then
        assert.is_true(has("info", "starting"))
        assert.are.equal(0, count("warn"))
        assert.are.equal(0, env.pings)
    end)

    it("warns for a server process without a connected socket, without a ping", function()
        -- given
        env.status =
            { running = true, starting = false, socket_path = "/tmp/s.sock", ipc_status = { connected = false } }

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "running, but the socket is not connected: /tmp/s.sock (:MapStructRestart)"))
        assert.are.equal(0, env.pings)
    end)

    it("warns when the ping answers with an error", function()
        -- given
        env.ping_error = "Not connected"

        -- when
        health.check()

        -- then
        assert.is_true(has("warn", "ping failed: Not connected (:MapStructRestart)"))
        assert.are.equal(1, env.pings)
    end)

    it("shows the paths of the two log files", function()
        -- when
        health.check()

        -- then
        assert.is_true(has("info", "Neovim log: /tmp/nvim-test-log/mapstruct.nvim.log"))
        assert.is_true(has("info", "server log: /tmp/nvim-test-log/mapstruct.nvim-server.log"))
    end)

    it("names the default log of the server when log_file is false", function()
        -- given
        config.options = config.merge({ jar_path = "/jars/mapstruct-path-explorer.jar", log_file = false })

        -- when
        health.check()

        -- then
        assert.is_true(has("info", "server log: the default of the server (log_file is not set)"))
        assert.is_false(has("info", "v:false"))
        assert.are.equal(0, count("error"))
    end)

    it("checks jdtls also when use_jdtls_classpath is false", function()
        -- given: only the server classpath comes from the option; the type lookups still need jdtls
        config.options = config.merge({ jar_path = "/jars/mapstruct-path-explorer.jar", use_jdtls_classpath = false })

        -- when
        health.check()

        -- then
        assert.is_true(
            has("info", "use_jdtls_classpath is false: the server classpath comes from the classpath option")
        )
        assert.is_true(has("ok", "jdtls (/project): ready"))
        assert.are.equal(7, env.ready_bufnr)
    end)

    it("reports that jdtls is not attached when there is no jdtls client", function()
        -- given
        env.clients = {}

        -- when
        health.check()

        -- then
        assert.is_true(has("info", "jdtls is not attached: open a Java file of the project"))
        assert.is_nil(env.ready_bufnr)
    end)

    it("reports a jdtls client that has not loaded the project yet", function()
        -- given
        env.jdtls_ready = false

        -- when
        health.check()

        -- then
        assert.is_true(has("info", "jdtls (/project): not ready yet"))
        assert.is_false(has("ok", "jdtls (/project): ready"))
        assert.are.equal(7, env.ready_bufnr)
    end)

    it("does not ask a jdtls client that has no attached buffer", function()
        -- given
        env.clients = { { root_dir = "/project", attached_buffers = {} } }

        -- when
        health.check()

        -- then
        assert.is_true(has("info", "jdtls (/project): no attached buffer"))
        assert.is_false(has("info", "not ready yet"))
        assert.is_nil(env.ready_bufnr)
    end)
end)
