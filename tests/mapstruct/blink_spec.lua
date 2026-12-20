local helper = require("reef.spec_helper")

local STUBS = {
    "reef.log",
    "mapstruct",
    "mapstruct.config",
    "blink.cmp.types",
    "mapstruct.blink",
}

describe("mapstruct.blink", function()
    local blink
    local engine
    local logged
    local setup_calls
    local answers

    local function noop() end

    --- Run `get_completions` of a new source; the answers for blink go to `answers`.
    ---@param ctx? table
    ---@return fun() cancel
    local function complete(ctx)
        local source = blink.new()
        return source:get_completions(ctx or { cursor = { 3, 7 }, bufnr = 9 }, function(response)
            table.insert(answers, response)
        end)
    end

    --- Answer the pending engine request.
    ---@param result? table
    ---@param err? string
    ---@param reason? string
    local function answer(result, err, reason)
        engine.callback(result, err, reason)
    end

    before_each(function()
        helper.reset_vim()
        logged = { debug = {}, info = {}, warn = {}, error = {} }
        setup_calls = {}
        answers = {}
        engine = {}

        local logger = { set_level = noop }
        for level, calls in pairs(logged) do
            logger[level] = function(...)
                table.insert(calls, { ... })
            end
        end
        helper.stub_module("reef.log", {
            new = function()
                return logger
            end,
            level_to_number = function()
                return 1
            end,
        })
        helper.stub_module("mapstruct", {
            setup = function(opts)
                table.insert(setup_calls, opts)
                return true
            end,
            get_completions = function(params, callback)
                engine.params = params
                engine.callback = callback
            end,
        })
        helper.stub_module("mapstruct.config", {
            get = function()
                return {}
            end,
        })
        helper.stub_module("blink.cmp.types", {
            CompletionItemKind = { Variable = 6, Field = 5, Property = 10 },
        })
        vim.lsp.protocol.InsertTextFormat = { PlainText = 1 }
        blink = helper.reload("mapstruct.blink")
    end)

    after_each(function()
        helper.clear_stub_modules(STUBS)
    end)

    describe("new", function()
        it("does not run the engine setup for empty opts", function()
            -- when
            blink.new({})

            -- then
            assert.are.same({}, setup_calls)
        end)

        it("runs the engine setup one time with the given opts", function()
            -- given
            local opts = { log_level = "debug" }

            -- when
            blink.new(opts)

            -- then
            assert.are.equal(1, #setup_calls)
            assert.are.equal(opts, setup_calls[1])
        end)
    end)

    describe("get_completions", function()
        it("logs an error with a reason at debug and not at warn", function()
            -- given
            complete()

            -- when
            answer(nil, "not in a string", "not_in_string")

            -- then
            assert.are.equal(1, #logged.debug)
            assert.are.same({}, logged.warn)
        end)

        it("logs an error without a reason at warn", function()
            -- given
            complete()

            -- when
            answer(nil, "boom", nil)

            -- then
            assert.are.equal(1, #logged.warn)
            assert.are.same({ "get_completions failed:", "boom" }, logged.warn[1])
            assert.are.same({}, logged.debug)
        end)

        it("marks the empty answer for jdtls_not_ready as incomplete forward", function()
            -- given
            complete()

            -- when
            answer(nil, "jdtls is starting", "jdtls_not_ready")

            -- then
            assert.are.same({ items = {}, is_incomplete_forward = true, is_incomplete_backward = false }, answers[1])
        end)

        it("marks the empty answer for server_unavailable as incomplete forward", function()
            -- given
            complete()

            -- when
            answer(nil, "no server", "server_unavailable")

            -- then
            assert.are.same({ items = {}, is_incomplete_forward = true, is_incomplete_backward = false }, answers[1])
        end)

        it("marks the empty answer for not_in_mapping as complete", function()
            -- given
            complete()

            -- when
            answer(nil, "not in a mapping", "not_in_mapping")

            -- then
            assert.are.same({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false }, answers[1])
        end)

        it("marks the empty answer for not_initialized as complete", function()
            -- given
            complete()

            -- when
            answer(nil, "not initialized", "not_initialized")

            -- then
            assert.are.same({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false }, answers[1])
        end)

        it("marks the empty answer for an error without a reason as complete", function()
            -- given
            complete()

            -- when
            answer(nil, "boom", nil)

            -- then
            assert.are.same({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false }, answers[1])
        end)

        it("passes a 0-based row, the column, the buffer and a cancel token to the engine", function()
            -- when
            complete({ cursor = { 3, 7 }, bufnr = 9 })

            -- then
            assert.are.equal(2, engine.params.row)
            assert.are.equal(7, engine.params.col)
            assert.are.equal(9, engine.params.bufnr)
            assert.are.same({ cancelled = false }, engine.params.cancel_token)
        end)

        it("does not call blink for a late engine answer after the returned cancel function ran", function()
            -- given
            local cancel = complete()

            -- when
            cancel()
            answer({ completions = { { name = "id", type = "java.lang.Long", kind = "FIELD" } } })

            -- then
            assert.is_true(engine.params.cancel_token.cancelled)
            assert.are.same({}, answers)
        end)

        it("calls blink for an engine answer when the request is not cancelled", function()
            -- given
            complete()

            -- when
            answer({ completions = {} })

            -- then
            assert.are.equal(1, #answers)
        end)

        it("builds one item for each completion of a good result", function()
            -- given
            complete()

            -- when
            answer({
                completions = {
                    { name = "id", type = "java.lang.Long", kind = "FIELD" },
                    { name = "name", type = "java.lang.String", kind = "GETTER" },
                },
            })

            -- then
            assert.are.equal(2, #answers[1].items)
            assert.are.equal("id", answers[1].items[1].label)
            assert.are.equal("Long", answers[1].items[1].labelDetails.description)
            assert.is_false(answers[1].is_incomplete_forward)
            assert.is_false(answers[1].is_incomplete_backward)
        end)

        it("maps the field kind to the blink item kind", function()
            -- given
            complete()

            -- when
            answer({
                completions = {
                    { name = "a", type = "x.A", kind = "PARAMETER" },
                    { name = "b", type = "x.B", kind = "GETTER" },
                    { name = "c", type = "x.C", kind = "SETTER" },
                    { name = "d", type = "x.D", kind = "FIELD" },
                },
            })

            -- then
            local items = answers[1].items
            assert.are.same({ 6, 5, 10, 5 }, { items[1].kind, items[2].kind, items[3].kind, items[4].kind })
        end)

        it("gives no items for a result without completions", function()
            -- given
            complete()

            -- when
            answer({})

            -- then
            assert.are.same({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false }, answers[1])
        end)
    end)
end)
