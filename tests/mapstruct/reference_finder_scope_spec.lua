local helper = require("reef.spec_helper")

describe("mapstruct.reference_finder search scope", function()
    local finder
    local config
    local vim_state
    local client
    local switched
    local fell_back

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

    before_each(function()
        _, vim_state = helper.reset_vim()
        switched = {}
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
                end
                return true
            end,
            -- Never answers: these tests check only which scope the search starts with.
            request = function()
                return true, 1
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
end)
