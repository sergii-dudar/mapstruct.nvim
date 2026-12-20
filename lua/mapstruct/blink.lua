-- MapStruct Completion Source for blink.cmp
-- Provides path completion for MapStruct @Mapping annotations
-- This is a thin wrapper around the isolated MapStruct module

local mapstruct = require("mapstruct")
local logging_util = require("reef.log")
local log = logging_util.new({ name = "MapStruct.BlinkSource", filename = "mapstruct.nvim.log" })

--- @class blink.cmp.Source
local source = {}
local completion_item_kind = nil

-- Reasons of `mapstruct.get_completions` that pass with time (jdtls finishes its start, the
-- server comes up). The empty answer for them is marked incomplete, so that blink asks again
-- at the next key and does not keep the empty list for the rest of the word.
local RETRY_REASONS = {
    jdtls_not_ready = true,
    server_unavailable = true,
}

--- Suppress blink.cmp's manual-trigger "Loading..." placeholder menu (idempotent).
---
--- On a manual (`<C-space>`) trigger, blink arms a 500ms timer that draws a "Loading..."
--- item (blink/cmp/completion/init.lua -> menu.open_loading). Only the next show or hide of
--- the completion list stops that timer or replaces the item. The MapStruct source is
--- IPC/JDTLS-backed and can answer late (server start, type resolution, retries), so the
--- placeholder can stay on screen for all that time. The engine answers every request that
--- is not cancelled (the context resolution has a watchdog), so this is a display choice
--- and not a guard against a missing answer. There is no config knob for the loading menu,
--- so we replace menu.open_loading with a no-op: nothing is shown until real items arrive
--- (which still render normally via menu.open_with_items).
--- NOTE: the replacement is global. From the moment this provider is created it applies to
--- every blink source and every filetype, for the rest of the session.
local function suppress_loading_menu()
    local ok, menu = pcall(require, "blink.cmp.completion.windows.menu")
    if ok and not menu.__mapstruct_loading_suppressed then
        menu.__mapstruct_loading_suppressed = true
        menu.open_loading = function() end
    end
end

--- Initialize the blink.cmp MapStruct source.
---@param opts? table
---@return table
function source.new(opts)
    local self = setmetatable({}, { __index = source })
    self.opts = opts or {}

    -- blink core is loaded by the time it instantiates this source, so it is safe to
    -- reach into its menu window module here.
    suppress_loading_menu()

    -- The engine options normally come from `require("mapstruct").setup(opts)` (e.g. the lazy.nvim
    -- spec's `opts`, run when the plugin loads). Options given to the blink provider still work:
    -- they run setup again with them (commands are set up automatically).
    if next(self.opts) ~= nil then
        local success = mapstruct.setup(self.opts)
        if not success then
            return self
        end
    end

    -- Set log level for the blink source wrapper
    local log_level = self.opts.log_level or require("mapstruct.config").get().log_level
    if log_level then
        local numeric_level = logging_util.level_to_number(log_level)
        log.set_level(numeric_level)
        log.info("Blink.cmp MapStruct source initialized")
    end

    return self
end

--- Enable the source only for Java mapper/builder files.
---@return boolean
function source:enabled()
    return mapstruct.is_mapper_file()
end

--- Return trigger characters for MapStruct path completion.
---@return string[]
function source:get_trigger_characters()
    return { "." }
end

--- Return a display-friendly simple type name.
---@param type_name string|nil
---@return string
local function simplify_type(type_name)
    if not type_name then
        return "Unknown"
    end
    -- Extract simple name from fully qualified name
    -- e.g., "java.lang.String" -> "String"
    local simple = type_name:match("%.([^%.]+)$") or type_name
    return simple
end

--- Return a documentation type name, shortening java.lang classes.
---@param type_name string|nil
---@return string
local function format_type_with_package(type_name)
    if not type_name then
        return "Unknown"
    end
    -- If it's a java.lang type, just show simple name
    if type_name:match("^java%.lang%.") then
        return simplify_type(type_name)
    end
    return type_name
end

--- Return blink.cmp completion item kinds.
---@return table
local function get_completion_item_kind()
    if not completion_item_kind then
        completion_item_kind = require("blink.cmp.types").CompletionItemKind
    end

    return completion_item_kind
end

--- Process MapStruct completion results into blink.cmp items.
---@param result table|nil
---@param completion_ctx table|nil
---@return table[]
local function process_completions(result, completion_ctx)
    if not result or not result.completions then
        return {}
    end

    local items = {}
    local completions = result.completions or {}
    local item_kind = get_completion_item_kind()

    for _, field_info in ipairs(completions) do
        -- Use appropriate kind based on field kind
        local kind
        local kind_label

        if field_info.kind == "PARAMETER" then
            kind = item_kind.Variable
            kind_label = "Parameter"
        elseif field_info.kind == "GETTER" then
            kind = item_kind.Field
            kind_label = "Getter Method"
        elseif field_info.kind == "SETTER" then
            kind = item_kind.Property
            kind_label = "Setter Method"
        else
            kind = item_kind.Field
            kind_label = "Field"
        end

        local simple_type = simplify_type(field_info.type)
        local full_type = format_type_with_package(field_info.type)

        local item = {
            label = field_info.name,
            labelDetails = {
                description = simple_type,
            },
            kind = kind,
            insertTextFormat = vim.lsp.protocol.InsertTextFormat.PlainText,
            insertText = field_info.name,
            documentation = {
                kind = "markdown",
                value = string.format(
                    "**%s**: %s\n**Type:** `%s`\n**Kind:** %s%s%s\n**Path:** `%s%s`",
                    kind_label,
                    field_info.name,
                    full_type,
                    field_info.kind,
                    result.simpleName and ("\n**Source Class:** `" .. result.simpleName .. "`") or "",
                    result.packageName and ("\n**Package:** `" .. result.packageName .. "`") or "",
                    completion_ctx and completion_ctx.path_expression or "",
                    field_info.name
                ),
            },
            data = {
                mapstruct_field_type = field_info.type,
                mapstruct_field_kind = field_info.kind,
                mapstruct_class_name = result.className,
                mapstruct_package = result.packageName,
            },
        }
        table.insert(items, item)
    end

    return items
end

--- Get MapStruct completions for blink.cmp.
---@param ctx table
---@param callback fun(response: table)
---@return fun()
function source:get_completions(ctx, callback)
    ctx = ctx or {}
    local cursor = ctx.cursor or vim.api.nvim_win_get_cursor(0)

    -- Cancellation token handed to the engine. blink calls the returned cancel function when
    -- it replaces this request with a newer one for this provider (list:destroy() in
    -- blink/cmp/sources/lib/provider). It does not call it when the menu is only closed: such
    -- a request runs to its end and blink drops the answer. The engine checks the token
    -- before answering and before scheduling a retry, so a superseded request cannot resurface.
    local token = { cancelled = false }

    -- Get cursor position (ctx uses 1-indexed line, 0-indexed character)
    local params = {
        bufnr = ctx.bufnr or vim.api.nvim_get_current_buf(),
        row = cursor[1] - 1, -- Convert to 0-indexed
        col = cursor[2], -- Already 0-indexed
        cancel_token = token,
    }

    -- Get completions from MapStruct module
    -- Note: get_completions will internally call get_completion_context
    mapstruct.get_completions(params, function(result, err, reason)
        if token.cancelled then
            return
        end

        if err then
            -- `reason` is set when there is nothing to complete here (the cursor is not in a
            -- mapping context, jdtls is not ready, the server is not available): that is the
            -- normal case for most requests in a mapper file. Without a reason it is a failure.
            if reason ~= nil then
                log.debug("get_completions: no completions:", reason, err)
            else
                log.warn("get_completions failed:", err)
            end
            callback({
                items = {},
                is_incomplete_forward = RETRY_REASONS[reason] == true,
                is_incomplete_backward = false,
            })
            return
        end

        -- result.completion_ctx contains the context if needed
        -- Process completions into blink.cmp format
        local items = process_completions(result, result.completion_ctx)

        callback({
            items = items,
            is_incomplete_forward = false,
            is_incomplete_backward = false,
        })
    end)

    -- Return cancel function
    return function()
        token.cancelled = true
    end
end

--- Resolve additional details for an item.
---@param item table
---@param callback fun(item: table)
function source:resolve(item, callback)
    -- All information is provided upfront
    callback(item)
end

return source
