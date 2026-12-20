local helper = require("reef.spec_helper")

describe("mapstruct.reference_finder search scope", function()
    local finder
    local config
    local vim_state
    local client
    local switched
    local fell_back
    local sent_settings
    local handlers
    local cancelled
    local picked
    local next_request_id

    local function noop() end

    local stubbed_modules = {
        "reef.log",
        "reef.lsp",
        "reef.java.ts",
        "reef.snacks.picker",
        "reef.ui.spinner",
        "mapstruct.reference_resolver",
        "mapstruct.config",
        "mapstruct.reference_finder",
    }

    --- Run `gr` on a type name in `file` (the type path: no @Mapping augmentation).
    ---@param file string
    ---@param opts? table
    local function gr(file, opts)
        vim_state.buffer_names[5] = file
        finder.find_references(vim.tbl_extend("force", {
            bufnr = 5,
            row = 0,
            col = 0,
            fallback = function()
                fell_back = true
            end,
        }, opts or {}))
    end

    --- Answer an open jdtls request the way the server does later, with a references result.
    ---@param id integer request id returned by the client stub
    ---@param locations? table
    local function answer(id, locations)
        handlers[id](nil, locations or {})
    end

    --- One reference location in a file that is not a generated impl.
    ---@return table
    local function location()
        return { uri = "file:///project/src/main/java/x/Other.java", range = { start = { line = 3, character = 4 } } }
    end

    before_each(function()
        _, vim_state = helper.reset_vim()
        switched = {}
        sent_settings = {}
        handlers = {}
        cancelled = {}
        picked = 0
        next_request_id = 0
        _G.Snacks = {
            picker = {
                pick = function()
                    picked = picked + 1
                end,
            },
        }
        fell_back = false
        client = {
            id = 1,
            name = "jdtls",
            root_dir = "/project",
            offset_encoding = "utf-16",
            settings = { java = { search = { scope = "all" } } },
            notify = function(_, method, params)
                if method == "workspace/didChangeConfiguration" then
                    table.insert(switched, params.settings.java.search.scope)
                    table.insert(sent_settings, params.settings)
                end
                return true
            end,
            -- Keeps the handler: a test answers later with `answer`, or never.
            request = function(_, _, _, handler)
                next_request_id = next_request_id + 1
                handlers[next_request_id] = handler
                return true, next_request_id
            end,
            cancel_request = function(_, id)
                table.insert(cancelled, id)
            end,
        }
        local logger = { debug = noop, info = noop, warn = noop, error = noop, set_level = noop }
        helper.stub_module("reef.log", {
            new = function()
                return logger
            end,
        })
        helper.stub_module("reef.lsp", {
            get_client_by_name = function()
                return client
            end,
        })
        helper.stub_module("reef.java.ts", {
            is_type_symbol_at = function()
                return true
            end,
        })
        helper.stub_module("reef.snacks.picker", {})
        helper.stub_module("reef.ui.spinner", { start = noop, stop = noop, update = noop, cancel = noop })
        helper.unload("mapstruct.reference_resolver")
        vim.fn.expand = function()
            return "PersonMapper"
        end
        vim.uv.fs_realpath = function(path)
            return path
        end
        vim.defer_fn = noop
        vim.schedule_wrap = function(fn)
            return fn
        end
        vim.inspect = vim.inspect or tostring
        vim.lsp.util = vim.lsp.util or {}
        vim.lsp.util.make_text_document_params = function()
            return { uri = "file:///project/src/main/java/x/PersonMapper.java" }
        end
        vim.uv.new_timer = function()
            return { start = noop, stop = noop, close = noop }
        end
        vim.lsp.util.locations_to_items = function(locations)
            local items = {}
            for index, loc in ipairs(locations) do
                items[index] = {
                    filename = "/project/src/main/java/x/Other.java",
                    lnum = loc.range.start.line + 1,
                    col = 5,
                    text = "x",
                }
            end
            return items
        end
        vim.tbl_get = function(tbl, ...)
            for _, key in ipairs({ ... }) do
                if type(tbl) ~= "table" then
                    return nil
                end
                tbl = tbl[key]
            end
            return tbl
        end
        config = helper.reload("mapstruct.config")
        finder = helper.reload("mapstruct.reference_finder")
    end)

    after_each(function()
        helper.clear_stub_modules(stubbed_modules)
        _G.Snacks = nil
    end)

    it("keeps the configured scope by default", function()
        -- when
        gr("/project/src/main/java/x/PersonMapper.java")

        -- then
        assert.is_true(fell_back)
        assert.are.same({}, switched)
    end)

    it("switches to project_search_scope for a file of the project", function()
        -- given
        config.options = config.merge({ project_search_scope = "projectOnly" })

        -- when
        gr("/project/src/main/java/x/PersonMapper.java")

        -- then
        assert.is_false(fell_back)
        assert.are.same({ "projectOnly" }, switched)
    end)

    it("does not switch for a file outside the project root", function()
        -- given
        config.options = config.merge({ project_search_scope = "projectOnly" })

        -- when
        gr("/elsewhere/src/main/java/x/PersonMapper.java")

        -- then
        assert.is_true(fell_back)
        assert.are.same({}, switched)
    end)

    it("uses an explicit opts.scope also when the option is off", function()
        -- when
        gr("/project/src/main/java/x/PersonMapper.java", { scope = "main" })

        -- then
        assert.are.same({ "main" }, switched)
    end)

    it("warns once about an unknown project_search_scope and keeps the configured scope", function()
        -- given
        config.options = config.merge({ project_search_scope = "bogus" })

        -- when
        gr("/project/src/main/java/x/PersonMapper.java")
        gr("/project/src/main/java/x/PersonMapper.java")

        -- then
        assert.is_true(fell_back)
        assert.are.same({}, switched)
        assert.are.equal(1, #vim_state.notifications)
        assert.matches("unknown project_search_scope bogus", vim_state.notifications[1].message)
    end)

    describe("one search at a time", function()
        local file = "/project/src/main/java/x/PersonMapper.java"

        before_each(function()
            config.options = config.merge({ project_search_scope = "projectOnly" })
        end)

        it("cancels the open request of the first search when a second search starts", function()
            -- given
            gr(file)

            -- when
            gr(file, { scope = "main" })

            -- then
            assert.are.same({ 1 }, cancelled)
        end)

        it("restores the configured scope before the second search switches it again", function()
            -- given
            gr(file)

            -- when
            gr(file, { scope = "main" })

            -- then
            assert.are.same({ "projectOnly", "all", "main" }, switched)
        end)

        it("does nothing for a late answer of the cancelled search", function()
            -- given
            gr(file)
            gr(file, { scope = "main" })

            -- when
            answer(1, { location() })

            -- then
            assert.are.equal(0, picked)
            assert.are.same({}, vim_state.notifications)
            assert.are.same({ "projectOnly", "all", "main" }, switched)
        end)

        it("opens the picker for the answer of the live search", function()
            -- given
            gr(file)
            gr(file, { scope = "main" })

            -- when
            answer(2, { location() })

            -- then
            assert.are.equal(1, picked)
        end)
    end)

    describe("restore of the scope", function()
        local file = "/project/src/main/java/x/PersonMapper.java"

        before_each(function()
            config.options = config.merge({ project_search_scope = "projectOnly" })
        end)

        it("sends the settings that the client has at restore time", function()
            -- given
            client.settings = { java = { search = { scope = "all" }, import = "old" }, other = 1 }
            gr(file)
            client.settings = { java = { search = { scope = "all" }, import = "new" }, other = 2 }

            -- when
            answer(1)

            -- then
            assert.are.equal(2, #sent_settings)
            assert.are.equal("new", sent_settings[2].java.import)
            assert.are.equal(2, sent_settings[2].other)
            assert.are.equal("all", sent_settings[2].java.search.scope)
        end)

        it("sends the scope all when the replaced settings have no scope key", function()
            -- given
            gr(file)
            client.settings = { java = { import = "new" } }

            -- when
            answer(1)

            -- then
            assert.are.equal("all", sent_settings[2].java.search.scope)
            assert.are.equal("new", sent_settings[2].java.import)
        end)

        it("sends the configured scope explicitly when it is not all", function()
            -- given
            client.settings = { java = { search = { scope = "main" } } }
            gr(file)
            client.settings = { java = { search = { scope = "main" } } }

            -- when
            answer(1)

            -- then
            assert.are.same({ "projectOnly", "main" }, switched)
        end)

        it("never mutates client.settings when it switches the scope", function()
            -- given
            local before = vim.deepcopy(client.settings)

            -- when
            gr(file)

            -- then
            assert.are.same({ "projectOnly" }, switched)
            assert.are.same(before, client.settings)
            assert.are_not.equal(client.settings, sent_settings[1])
        end)

        it("never mutates client.settings when it restores the scope", function()
            -- given
            local before = vim.deepcopy(client.settings)
            gr(file)

            -- when
            answer(1)

            -- then
            assert.are.same(before, client.settings)
            assert.are_not.equal(client.settings, sent_settings[2])
        end)

        it("restores the scope exactly one time when the references answer arrives", function()
            -- given
            gr(file)

            -- when
            answer(1, { location() })

            -- then
            assert.are.same({ "projectOnly", "all" }, switched)
            assert.are.equal(1, picked)
        end)
    end)
end)
