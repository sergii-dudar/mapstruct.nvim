local helper = require("reef.spec_helper")

describe("mapstruct.config", function()
    local config

    before_each(function()
        helper.reset_vim()
        config = helper.reload("mapstruct.config")
    end)

    after_each(function()
        helper.clear_stub_modules("mapstruct.config")
    end)

    it("returns a copy of defaults", function()
        -- given
        local defaults = config.get_defaults()

        -- when
        defaults.java_cmd = "jbr"

        -- then
        assert.are.equal("java", config.defaults.java_cmd)
    end)

    it("merges caller options over defaults without mutating defaults", function()
        -- given
        local opts = {
            java_cmd = "jbr",
            classpath = { "/classes" },
            request_timeout_ms = 42,
        }

        -- when
        local merged = config.merge(opts)

        -- then
        assert.are.equal("jbr", merged.java_cmd)
        assert.are.same({ "/classes" }, merged.classpath)
        assert.are.equal(42, merged.request_timeout_ms)
        assert.are.equal("java", config.defaults.java_cmd)
        assert.is_nil(config.defaults.classpath)
    end)

    it("has no default jar_path and the documented option defaults", function()
        -- when
        local defaults = config.get_defaults()

        -- then
        assert.is_nil(defaults.jar_path)
        assert.are.same({ "Mapper" }, defaults.mapper_file_patterns)
        assert.is_false(defaults.project_search_scope)
        assert.are.same({ "/test/" }, defaults.test_path_patterns)
        assert.are.equal("vertical", defaults.picker_layout)
        assert.matches("/mapstruct%.nvim%-server%.log$", defaults.log_file)
    end)

    it("returns the defaults before setup and the merged options after it", function()
        -- given
        local before = config.get()

        -- when
        config.options = config.merge({ picker_layout = "custom_vertical" })

        -- then
        assert.are.equal("vertical", before.picker_layout)
        assert.are.equal("custom_vertical", config.get().picker_layout)
    end)
end)
