local helper = require("reef.spec_helper")

describe("mapstruct.is_mapper_file", function()
    local mapstruct
    local vim_state
    local next_bufnr

    local function noop() end

    local stubbed_modules = {
        "reef.log",
        "reef.ui.spinner",
        "reef.java.classpath",
        "mapstruct.server",
        "mapstruct.ipc_client",
        "mapstruct.context",
        "mapstruct.config",
        "mapstruct",
    }

    --- A buffer with the given name and filetype (default "java").
    ---@param name string
    ---@param filetype? string
    ---@return integer
    local function buffer(name, filetype)
        next_bufnr = next_bufnr + 1
        vim_state.buffer_names[next_bufnr] = name
        vim.bo[next_bufnr].filetype = filetype or "java"
        return next_bufnr
    end

    before_each(function()
        _, vim_state = helper.reset_vim()
        next_bufnr = 0
        local logger = { debug = noop, info = noop, warn = noop, error = noop, set_level = noop }
        helper.stub_module("reef.log", {
            new = function()
                return logger
            end,
            level_to_number = function(level)
                return level
            end,
        })
        helper.stub_module("reef.ui.spinner", { start = noop, stop = noop })
        helper.stub_module("reef.java.classpath", { set_log_level = noop, clear_cache = noop })
        helper.stub_module("mapstruct.server", { set_log_level = noop })
        helper.stub_module("mapstruct.ipc_client", { set_log_level = noop })
        helper.stub_module("mapstruct.context", { set_log_level = noop })
        helper.unload({ "mapstruct.config", "mapstruct" })
        mapstruct = require("mapstruct")
    end)

    after_each(function()
        helper.clear_stub_modules(stubbed_modules)
    end)

    it("matches the class name with the default pattern", function()
        -- then
        assert.is_true(mapstruct.is_mapper_file(buffer("/p/src/main/java/x/PersonMapper.java")))
        assert.is_true(mapstruct.is_mapper_file(buffer("/p/src/main/java/x/MapperUtils.java")))
        assert.is_false(mapstruct.is_mapper_file(buffer("/p/src/main/java/x/PersonBuilder.java")))
        assert.is_false(mapstruct.is_mapper_file(buffer("/p/src/main/java/x/Person.java")))
    end)

    it("rejects non-Java buffers and files without the .java extension", function()
        -- then
        assert.is_false(mapstruct.is_mapper_file(buffer("/p/PersonMapper.java", "text")))
        assert.is_false(mapstruct.is_mapper_file(buffer("/p/PersonMapper.kt")))
    end)

    it("uses the mapper_file_patterns of setup, also when the jar check fails", function()
        -- when
        local ok = mapstruct.setup({ mapper_file_patterns = { "Mapper$", "Builder$" } })

        -- then
        assert.is_false(ok)
        assert.is_true(mapstruct.is_mapper_file(buffer("/p/PersonMapper.java")))
        assert.is_true(mapstruct.is_mapper_file(buffer("/p/PersonBuilder.java")))
        assert.is_false(mapstruct.is_mapper_file(buffer("/p/MapperUtils.java")))
    end)

    it("matches the type name of a jdt:// library buffer", function()
        -- given
        local mapper = "jdt://contents/lib.jar/com.x/LibMapper.java?=proj/lib.jar=/com.x(LibMapper.class"
        local builder = "jdt://contents/lib.jar/com.x/LibBuilder.class?=proj/lib.jar=/com.x(LibBuilder.class"

        -- then
        assert.is_true(mapstruct.is_mapper_file(buffer(mapper)))
        assert.is_false(mapstruct.is_mapper_file(buffer(builder)))
    end)

    it("reads the type of a jdt:// buffer from the last path segment only", function()
        -- given: the form of a real jdtls name; the jar and the package also contain ".java"
        local mapper = "jdt://contents/acme.javalib-1.0.jar/com.acme.java.lib/UserMapper.class"
            .. "?=proj/%5C/m2%5C/acme.javalib-1.0.jar=/maven.pomderived=/true=/%3Ccom.acme.java.lib%28UserMapper.class"
        local not_a_mapper = "jdt://contents/Mapper.java.jar/com.acme.Mapper.java.x/User.java"
            .. "?=proj/%3Ccom.acme.Mapper.java.x%28User.class"

        -- then
        assert.is_true(mapstruct.is_mapper_file(buffer(mapper)))
        assert.is_false(mapstruct.is_mapper_file(buffer(not_a_mapper)))
    end)
end)
