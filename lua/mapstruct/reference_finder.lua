-- MapStruct-aware `gr` (references).
--
-- Standard `gr` (textDocument/references) on a model/DTO field only surfaces the
-- getter/setter calls MapStruct emits into the generated `*MapperImpl.java`; the
-- `@Mapping(source=…)` / `@Mapping(target=…)` and `@ValueMapping(source=…/target=…)`
-- declarations in the mapper types are invisible to JDTLS (opaque string literals). This
-- module surfaces those declaration lines too, alongside the native references, in one
-- Snacks picker.
--
-- Discovery — references for the symbol under the cursor AND, when the cursor is on the
-- DECLARATION of a field / accessor, its sibling field/accessors (get/set/is + record
-- accessor) declared in the same enclosing type, unioned (MapStruct emits accessor-based
-- code, so a bare field alone can miss the generated usages). On a usage, a parameter or a
-- local variable only the cursor symbol is searched: the members of the enclosing type are
-- then unrelated to it. The locations both feed the native items and anchor a per-reference
-- @Mapping resolution. For each reference that lands in a generated *MapperImpl.java we
-- resolve the exact interface @Mapping that produced it (reference_resolver, treesitter on
-- the impl buffer, which is loaded only after its file passed the "generated impl" check
-- on the path / the head of the file — a hand-written `*Impl.java` is never loaded):
--   field usage in *MapperImpl.java
--     --(resolve_sinks: enclosing @Override mapping method + target setter "sink")-->
--   deeply-nested paths compile into private helper methods that override nothing, so
--   the walk climbs helper -> caller (call-site search) until it reaches the public
--   method, carrying the leaf sink;
--     --(class `extends`/`implements` clause -> textDocument/definition)-->
--   resolve the mapper type, gate on @Mapper, then keep only that method's
--   @Mapping(target ~ sink). So `gr` on `Product.name` no longer drags in `Country.name`,
--   `Department.name`, or a target-side `name` from unrelated methods.
-- A reference with no target setter — a field used inside a `conditionExpression` /
-- `expression` / `defaultExpression` `java(…)` block (which compiles to an `if (…)` guard,
-- not an assignment) — resolves to a method-only descriptor, and we surface that method's
-- @Mapping lines whose expression-family attribute mentions the field.
--
-- Presentation — a single SYNCHRONOUS finder over lists we own: @Mapping declarations
-- on top, source references next, test references at the bottom (hidden by default,
-- <C-t> toggles; the choice is persisted in the `state_file` option). We build the native items ourselves (mirroring Snacks'
-- `include_current = false`) rather than composing the built-in async `lsp_references`
-- finder, because re-running that finder on every <C-t> dropped the injected @Mapping
-- items; a synchronous finder makes the toggle deterministic. We still reuse the
-- Snacks picker chrome (layout, previewer, jump, sort). A failed references request
-- (jdtls `Internal error`, e.g. a JDT crash while resolving a library's attached sources)
-- is reported, never folded into "No references found": an error notification replaces
-- the spinner when nothing can be shown, a warning precedes the picker when the results
-- are partial (see report_request_errors). A single failed `@Mapping` lookup is logged and
-- skipped; it never costs the references that were found.
--
-- One search at a time — a new `find_references` first cancels the search that is still
-- active (`active_search`): its open jdtls requests are cancelled, its temporary scope is
-- restored, its watchdog and spinner stop, and an answer that still arrives for it does
-- nothing. So two searches never share the scope switch or the spinner.
--
-- Scope — jdtls searches with its `java.search.scope` preference (`all` | `main` |
-- `projectOnly`, see jdtls-config-util). The configured value is `all` (the preference also
-- scopes workspace/symbol, which must see library classes); a search that needs another
-- value gets it for ONE search: the live preference is switched through
-- workspace/didChangeConfiguration right before the references requests and restored once
-- they have all answered, or when the search ends in another way (override_search_scope).
-- Plain `gr` in a file of the project uses the `project_search_scope` option (e.g.
-- `projectOnly`: fast, no libraries; default false = no switch); `gr` in library code (jdt://
-- class file, a file outside the jdtls root) stays on the configured `all`; `opts.scope`
-- (`gR` / `gM` in java-config.lua) names the scope explicitly.
-- Entry point:
-- `M.find_references(opts)`, registered as the Java `references` navigation handler in
-- `utils/lang/java/lsp-java.lua`; defers to `opts.fallback` when there is no jdtls
-- client / no symbol under the cursor.

local lsp_util = require("reef.lsp")
local java_ts = require("reef.java.ts")
local picker_util = require("reef.snacks.picker")
local reference_resolver = require("mapstruct.reference_resolver")
local spinner = require("reef.ui.spinner")
local logging_util = require("reef.log")
local config = require("mapstruct.config")
local log = logging_util.new({ name = "MapStructRefs", filename = "mapstruct.nvim.log" })

-- Search-spinner notifier id + the watchdog timeout (ms) of each phase of a search (the
-- references requests, then the @Mapping lookups): the spinner can never be left spinning,
-- and a lookup that hangs cannot hold back the references that were found.
local SPINNER_ID = "mapstruct-references"
local SPINNER_TIMEOUT_MS = 30000

-- Most lines read from the head of an on-disk `*Impl.java` to find its `@Generated`
-- annotation (the read stops earlier, at the class declaration).
local IMPL_HEAD_MAX_LINES = 400

local M = {}

--- Persisted setting (reef.state → the `state_file` option, a JSON file): include `src/test`
--- references in the picker. <C-t> toggles it and the choice survives restarts. A Neovim
--- instance reads the file one time, so another running instance sees the change only after
--- its own restart or its own toggle. Useful while working on tests.
M.SHOW_TESTS_KEY = "java.references.show_tests"

local state_store = nil ---@type reef.state.Store|nil

--- The store of the persisted picker settings, created on first use with the `state_file` option.
---@return reef.state.Store
local function state()
    if state_store == nil then
        state_store = require("reef.state").new({ path = config.get().state_file })
    end
    return state_store
end

--- The "show tests" choice of this session when the state file could not be written (nil = the
--- store has it), so that <C-t> still works without a writable `state_file`.
---@type boolean|nil
local session_show_tests = nil

--- Whether the failed write of the state file was already reported (one warning, not one per <C-t>).
local warned_state_write = false

--- Whether test references are shown: the session value after a failed write, else the persisted one.
---@return boolean
local function show_tests_enabled()
    if session_show_tests ~= nil then
        return session_show_tests
    end
    return state().get(M.SHOW_TESTS_KEY, false) == true
end

--- Flip the "show tests" choice and persist it. A state file that cannot be written (missing
--- folder, `~` in the path, read-only) must not break the toggle: the new value then lives in
--- this session only, and one warning says so.
---@return boolean shown the new value
---@return boolean persisted whether the state file has it
local function toggle_show_tests()
    local shown = not show_tests_enabled()
    local ok, err = pcall(function()
        state().set(M.SHOW_TESTS_KEY, shown)
    end)
    if ok then
        session_show_tests = nil
        return shown, true
    end
    session_show_tests = shown
    log.warn("cannot write the state file:", err)
    if not warned_state_write then
        warned_state_write = true
        vim.notify(
            ("[MapStruct] cannot save the test references choice (state_file %s): %s"):format(
                tostring(config.get().state_file),
                tostring(err)
            ),
            vim.log.levels.WARN
        )
    end
    return shown, false
end

--- Cheap URI prefilter for reference locations worth inspecting as a generated
--- mapper impl. MapStruct names the generated class `<X>Impl` where the mapper type
--- `<X>` need NOT contain "Mapper" (it can be any name, e.g. `FooConverter`), so we
--- only require the `Impl` suffix here — no "Mapper" in the name, no generated-dir.
--- The "generated" check (qualifies_as_generated_impl, no buffer needed) and the decisive
--- parent `@Mapper` gate (declares_mapper, on the loaded mapper buffer) run afterwards.
---@param uri string
---@return boolean
local function candidate_impl_uri(uri)
    if type(uri) ~= "string" then
        return false
    end
    if vim.startswith(uri, "jdt://") then
        local type_name = uri:match("([%w_%$]+)%.class") or uri:match("([%w_%$]+)%.java")
        return type_name ~= nil and type_name:match("Impl$") ~= nil
    end
    return vim.uri.to_fname(uri):match("Impl%.java$") ~= nil
end

--- Whether an `*Impl` reference target looks annotation-processor-generated. Decided WITHOUT
--- loading a buffer, so a reference in a hand-written `*ServiceImpl.java` costs one short
--- file read and no `BufRead` / `FileType` / LSP attach. Signals:
---  • on-disk path — Maven `target/generated-sources/…` and `target/generated-test-sources/…`
---    (the impl of a mapper in `src/test`), Gradle `build/generated/…` (main and test).
---  • on-disk content — a `@Generated` annotation (`javax.annotation.processing.Generated`,
---    retention SOURCE — so it is present in generated `.java` but absent from decompiled
---    library bytecode) in the head of the file. It stands before the class declaration, so
---    the read stops there (or after IMPL_HEAD_MAX_LINES lines).
---  • library (`jdt://`) — `@Generated` is stripped from bytecode, so accept here and
---    let the parent `@Mapper` gate decide.
--- This is a candidate filter only; declares_mapper is what actually confirms a
--- MapStruct mapper (so non-MapStruct generated `*Impl` classes are rejected there).
---@param uri string
---@return boolean
local function qualifies_as_generated_impl(uri)
    if vim.startswith(uri, "jdt://") then
        return true
    end
    local file = vim.uri.to_fname(uri)
    if file:find("/target/generated%-[%w%-]*sources/") or file:find("/build/generated/") then
        return true
    end
    local ok, head = pcall(vim.fn.readfile, file, "", IMPL_HEAD_MAX_LINES)
    if not ok then
        return false
    end
    for _, line in ipairs(head) do
        if line:find("@Generated") then
            return true
        end
        -- The class declaration (only modifiers before the keyword): no `@Generated` came before it.
        if line:find("^[%a%s]*%f[%a]class%s+[%w_$]") then
            return false
        end
    end
    return false
end

--- Whether a loaded buffer declares a type annotated `@Mapper` (org.mapstruct.Mapper,
--- retention CLASS — visible in both source and decompiled bytecode). This is the
--- decisive gate: only after a resolved supertype is confirmed a MapStruct mapper do
--- we scan it, so generated `*Impl` classes from other processors (Dagger, Lombok,
--- Immutables, …) are ignored. Excludes `@MapperConfig` via a word boundary.
---@param bufnr integer
---@return boolean
local function declares_mapper(bufnr)
    for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, 400, false)) do
        if line:find("@Mapper%f[%W]") then
            return true
        end
    end
    return false
end

--- Normalize an LSP definition/declaration result into a single location.
--- Handles `Location`, `Location[]`, and `LocationLink[]` shapes.
---@param result any
---@return { uri: string, line: integer, character: integer }|nil
local function first_location(result)
    if not result then
        return nil
    end
    if result.uri or result.targetUri then
        result = { result }
    end
    local loc = result[1]
    if not loc then
        return nil
    end
    local uri = loc.uri or loc.targetUri
    local range = loc.range or loc.targetSelectionRange or loc.targetRange
    if not uri or not range then
        return nil
    end
    return { uri = uri, line = range.start.line, character = range.start.character }
end

--- Locate the position of the mapper type name in a generated impl's supertype
--- clause, so a `textDocument/definition` there resolves the mapper. Only accepts a
--- class whose own name ends in `Impl` (the MapStruct-generated shape), then:
---  • interface mapper — `class FooImpl implements Foo` (`implements`).
---  • abstract-class mapper — `class FooImpl extends Foo` (`extends`); these use
---    `protected abstract` mapping methods, common for `@Mapping`-heavy ISO 20022
---    document mappers.
--- Match `extends` first (an abstract-class mapper only extends the mapper), then
--- fall back to `implements`. The class declaration sits near the top of a generated
--- impl, so only the head is scanned.
---@param bufnr integer
---@return { row: integer, col: integer }|nil # 0-indexed row/col of the mapper type name
local function mapper_impl_supertype_pos(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, 400, false)
    for idx, line in ipairs(lines) do
        local cls = line:match("class%s+([%w_$]+)")
        if cls then
            -- First top-level class in a generated impl file. If it isn't an `*Impl`,
            -- this isn't the generated shape we expect — stop.
            if not cls:match("Impl$") then
                return nil
            end
            local _, kw_end = line:find("extends%s+")
            if not kw_end then
                _, kw_end = line:find("implements%s+")
            end
            return kw_end and { row = idx - 1, col = kw_end } or nil
        end
    end
    return nil
end

--- `test_path_patterns` entries already reported as unusable, so that a wrong option warns one
--- time, not once per `gr`.
---@type table<any, boolean>
local warned_test_patterns = {}

--- Build the "is this file a test source" test for one picker. Test references are hidden by
--- default (toggle back with <C-t>). Heuristic: the lowercase path matches one of the
--- `test_path_patterns` option (Lua patterns; default a `test` directory segment — e.g.
--- `…/src/test/java/…`). The option is read one time here, not once per reference.
--- A malformed entry must not cost the search result. Lua has no way to check a pattern before
--- it is used (the matcher raises the error only when it reaches the bad part), so every match
--- runs under `pcall`: the first error drops that entry for this picker and warns one time.
---@return fun(file: any): boolean is_test_ref
local function test_ref_matcher()
    local patterns = config.get().test_path_patterns
    if type(patterns) ~= "table" then
        patterns = {}
    end
    local unusable = {} ---@type table<any, boolean>
    return function(file)
        if type(file) ~= "string" then
            return false
        end
        local path = file:lower()
        for _, pattern in ipairs(patterns) do
            if not unusable[pattern] then
                local ok, found = pcall(string.find, path, pattern)
                if not ok then
                    unusable[pattern] = true
                    if not warned_test_patterns[pattern] then
                        warned_test_patterns[pattern] = true
                        vim.notify(
                            ("[MapStruct] ignoring the test_path_patterns entry %s: %s"):format(
                                vim.inspect(pattern),
                                tostring(found)
                            ),
                            vim.log.levels.WARN
                        )
                    end
                elseif found then
                    return true
                end
            end
        end
        return false
    end
end

--- Whether a native reference item is the symbol under the cursor (the location
--- `gr` was invoked on). Mirrors Snacks' `include_current = false` filter
--- (snacks/picker/source/lsp/init.lua): drop only the cursor location, so `gr` on
--- a declaration removes the self-match (leaving real usages) while `gr` on a usage
--- still lists the declaration. Without this, an unused field returns exactly one
--- location — itself — which the picker's `auto_confirm` silently jumps to.
---@param item vim.quickfix.entry
---@param cur_file string normalized current file path
---@param cur_lnum integer 1-indexed cursor line
---@return boolean
local function is_current_location(item, cur_file, cur_lnum)
    if not item.filename or vim.fs.normalize(item.filename) ~= cur_file then
        return false
    end
    if not item.lnum then
        return false
    end
    if item.lnum == cur_lnum then
        return true
    end
    if item.end_lnum then
        return item.lnum <= cur_lnum and item.end_lnum >= cur_lnum
    end
    return false
end

--- Build a Snacks picker item from a location-like table. `end_pos` ({1-indexed lnum,
--- 0-indexed exclusive end col}) makes the Snacks preview highlight the symbol span — the
--- word itself, exactly as `Snacks.picker.lsp_references` does (`pos`→`end_pos` extmark in
--- snacks/picker/core/preview.lua) — instead of only the result line.
---@param file string absolute path or jdt:// uri
---@param lnum integer 1-indexed line
---@param col integer 0-indexed column
---@param text string
---@param end_pos? integer[] {lnum, col} end of the highlight span (exclusive col)
---@return snacks.picker.finder.Item
local function make_item(file, lnum, col, text, end_pos)
    return {
        text = file .. " " .. (text or ""),
        file = file,
        pos = { lnum, col },
        end_pos = end_pos,
        line = text,
    }
end

--- End of a native reference's highlight span (the symbol under the range), as
--- `Snacks.picker.source.lsp` builds it: the quickfix end that `vim.lsp.util.locations_to_items`
--- sets for every location (Neovim 0.13). Returns nil for an entry without it (the highlight
--- then falls back to the line).
---@param qf vim.quickfix.entry
---@return integer[]|nil # {lnum, col} exclusive end col (0-indexed)
local function native_end_pos(qf)
    if qf.end_lnum and qf.end_col then
        return { qf.end_lnum, qf.end_col - 1 }
    end
    return nil
end

--- Open the references picker over lists we fully control: `@Mapping` declarations
--- on top, then source references, then test references at the bottom. A single
--- SYNCHRONOUS finder returns the current view, so <C-t> (toggle tests) re-runs it
--- deterministically — the @Mapping items are always re-emitted. (An earlier version
--- used a multi-finder with the built-in async `lsp_references` finder; re-running
--- that on every toggle dropped the injected @Mapping items, so we own the item list
--- instead and reuse only the Snacks picker chrome — layout, previewer, jump, sort.)
---@param mapping_items snacks.picker.finder.Item[] precomputed @Mapping lines (may be empty)
---@param native_items snacks.picker.finder.Item[] native references (declaration already filtered out)
---@param scope_tag? string " [scope]" suffix for the title / notice when a scope was forced
local function open_picker(mapping_items, native_items, scope_tag)
    -- The `picker_layout` option: a Snacks preset name or layout table (the user can give the
    -- layout of their standard lsp_references picker).
    local layout = config.get().picker_layout

    -- Split native references into source vs test so tests can sit at the bottom and
    -- be hidden by default.
    local is_test_ref = test_ref_matcher()
    local sources, tests = {}, {}
    for _, item in ipairs(native_items) do
        if is_test_ref(item.file) then
            table.insert(tests, item)
        else
            table.insert(sources, item)
        end
    end

    if #mapping_items == 0 and #sources == 0 and #tests == 0 then
        vim.notify("No references found" .. (scope_tag or ""), vim.log.levels.INFO)
        return
    end

    local base_title = (#mapping_items > 0 and "Jdtls References (+@Mapping)" or "Jdtls References")
        .. (scope_tag or "")
    -- Show tests when they are the only thing to show (else the picker would look
    -- empty), regardless of the persisted flag.
    local force_tests = #mapping_items == 0 and #sources == 0 and #tests > 0
    -- A single visible item is confirmed without a picker (`auto_confirm`) only when no test
    -- reference is hidden behind it: else the jump would hide that test usages exist, because
    -- the title hint below is never seen.
    local tests_hidden = #tests > 0 and not force_tests and not show_tests_enabled()

    --- Title with a `<C-t> show|hide N test refs` hint whenever test references exist,
    --- so a hidden `src/test` usage is never mistaken for a missing one and the way back
    --- is always visible. Tests that are forced (nothing else to show) cannot be hidden,
    --- so they get a plain marker instead of a toggle hint.
    ---@return string
    local function title_for()
        if #tests == 0 then
            return base_title
        end
        if force_tests then
            return base_title .. " · test refs only"
        end
        return ("%s · <C-t> %s %d test ref%s"):format(
            base_title,
            show_tests_enabled() and "hide" or "show",
            #tests,
            #tests == 1 and "" or "s"
        )
    end

    -- Rank groups so order is preserved even while filtering: @Mapping (0), source
    -- refs (1), test refs (2). Test visibility follows the session-persistent flag
    -- (persisted `java.references.show_tests`), re-read on every finder run so <C-t> toggles
    -- take effect and carry to the next picker.
    local function build()
        local show_tests = show_tests_enabled() or force_tests
        local items = {}
        for _, it in ipairs(mapping_items) do
            it.rank = 0
            items[#items + 1] = it
        end
        for _, it in ipairs(sources) do
            it.rank = 1
            items[#items + 1] = it
        end
        if show_tests then
            for _, it in ipairs(tests) do
                it.rank = 2
                items[#items + 1] = it
            end
        end
        return items
    end

    Snacks.picker.pick({
        title = title_for(),
        format = "file",
        auto_confirm = not tests_hidden,
        layout = layout,
        sort = { fields = { "rank", { name = "score", desc = true }, "idx" } },
        finder = build,
        win = {
            input = { keys = { ["<c-t>"] = { "toggle_tests", mode = { "i", "n" }, desc = "Toggle test references" } } },
            list = { keys = { ["<c-t>"] = { "toggle_tests", mode = { "n" }, desc = "Toggle test references" } } },
        },
        actions = {
            -- A `@Mapping` / reference can live in a `jdt://` (decompiled library) mapper,
            -- whose source loads asynchronously; keep the jump position honest so we don't
            -- get parked on line 1 (see reef.snacks.picker.reposition_after_jump).
            confirm = picker_util.confirm_with_reposition,
            -- Flip the persisted flag so the choice carries to later pickers (and to this
            -- session only when the state file cannot be written, see toggle_show_tests).
            toggle_tests = function(picker)
                local shown, persisted = toggle_show_tests()
                vim.notify(
                    ("Test references %s (%s)"):format(
                        shown and "shown" or "hidden",
                        persisted and "persisted" or "this session only"
                    ),
                    vim.log.levels.INFO
                )
                -- Re-render the title hint (`picker.title` feeds the `{title}` placeholder).
                if picker.update_titles then
                    picker.title = title_for()
                    picker:update_titles()
                end
                picker:find()
            end,
        },
    })
end

--- Valid values of the jdtls `java.search.scope` preference (ReferencesHandler.createSearchScope):
--- `all` = project sources + referenced projects + application libraries (+ JRE when inside it),
--- `main` = the same minus test code, `projectOnly` = sources + referenced projects only.
local SEARCH_SCOPES = { all = true, main = true, projectOnly = true }

--- Force `java.search.scope` for ONE reference search. jdtls reads the preference at the
--- start of each sub-search of a references request (the symbol, then for a field its
--- getter, setter and builder method), so the switch is sent (a notification, handled
--- by the server in order before the request) right before the requests, and the configured
--- value is restored by the returned function once every request has answered or the search
--- ended in another way (timeout, error, replaced by a new search). jdtls rebuilds its
--- Preferences from the settings map of every didChangeConfiguration, hence the full
--- `client.settings` is resent both times with only `java.search.scope` replaced; a client
--- without a `java` settings table is left alone (a partial map would reset every other
--- preference to its default). The restore sends the configured scope EXPLICITLY (`all` when
--- the setting is absent): jdtls keeps the previous value of a key missing from the map, so
--- resending the original settings without the key would leave the server on the overridden
--- scope (verified live: a `gM` left `gr` on `main`).
--- `client.settings` itself is never changed, so it always holds the configured scope; both
--- notifications copy it at the moment they are sent, so a setting that other code changed
--- while the search ran is not sent back in its old state by the restore.
---@param client vim.lsp.Client
---@param scope? "all"|"main"|"projectOnly"
---@return fun() restore idempotent; no-op when nothing was switched
local function override_search_scope(client, scope)
    local noop = function() end
    if not scope then
        return noop
    end
    local settings = client.settings
    if type(settings) ~= "table" or type(settings.java) ~= "table" then
        vim.notify(
            "[MapStruct] cannot switch java.search.scope: the jdtls client has no `java` settings",
            vim.log.levels.WARN
        )
        return noop
    end
    local configured = vim.tbl_get(settings, "java", "search", "scope") or "all"
    if configured == scope then
        return noop
    end

    --- A deep copy of the client's settings as they are NOW, with only `java.search.scope` replaced:
    --- by `value`, or without it by the configured scope written explicitly (`all` when absent).
    ---@param value? string
    ---@return table
    local function settings_with_scope(value)
        local current = client.settings
        local copy = type(current) == "table" and vim.deepcopy(current) or {}
        local java = type(copy.java) == "table" and copy.java or {}
        local search = type(java.search) == "table" and java.search or {}
        search.scope = value or search.scope or "all"
        java.search = search
        copy.java = java
        return copy
    end

    client:notify("workspace/didChangeConfiguration", { settings = settings_with_scope(scope) })
    log.debug("java.search.scope:", configured, "->", scope)
    local restored = false
    return function()
        if restored then
            return
        end
        restored = true
        local restored_settings = settings_with_scope(nil)
        client:notify("workspace/didChangeConfiguration", { settings = restored_settings })
        log.debug("java.search.scope: restored", restored_settings.java.search.scope)
    end
end

--- Last unknown `project_search_scope` value reported, so a wrong option warns once, not per `gr`.
---@type any
local warned_project_scope = nil

--- `java.search.scope` of a plain `gr` in a project file: the `project_search_scope` option, e.g.
--- `projectOnly` = project main + test sources, no libraries (~1 s; `all` parses every library
--- source mentioning the name: minutes). false / nil = no switch; an unknown value is reported
--- once and ignored.
---@return "all"|"main"|"projectOnly"|nil
local function project_search_scope()
    local scope = config.get().project_search_scope
    if not scope then
        return nil
    end
    if SEARCH_SCOPES[scope] then
        return scope
    end
    if warned_project_scope ~= scope then
        warned_project_scope = scope
        vim.notify(
            ("[MapStruct] unknown project_search_scope %s (all | main | projectOnly)"):format(tostring(scope)),
            vim.log.levels.WARN
        )
    end
    return nil
end

--- Whether `bufnr` is a file of the project the jdtls `client` serves: a real file under the
--- client's root. jdt:// class files and files outside the root (extracted dependency
--- sources) are library code, where a `projectOnly` search would hide the library's own usages.
---@param client vim.lsp.Client
---@param bufnr integer
---@return boolean
local function is_project_buffer(client, bufnr)
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == "" or name:match("^%a[%w+.-]*://") then
        return false
    end
    local root = client.root_dir or (client.config and client.config.root_dir)
    if type(root) ~= "string" or root == "" then
        return false
    end
    local function is_under(path, dir)
        path, dir = vim.fs.normalize(path), vim.fs.normalize(dir)
        return path:sub(1, #dir + 1) == dir .. "/"
    end
    return is_under(name, root) or is_under(vim.uv.fs_realpath(name) or name, vim.uv.fs_realpath(root) or root)
end

--- A search of `find_references` that has not ended yet. `cancel` ends it without a result: it
--- cancels the open jdtls requests, restores the scope and stops the watchdog and the spinner.
---@class mapstruct.ReferenceSearch
---@field cancel fun()

--- The search that is still active (nil when none). Only one runs at a time: a new
--- `find_references` cancels this one first. The table is also the "generation" token of the
--- search: every asynchronous step continues only while `active_search` is still its own
--- table, so an answer that arrives for an ended or replaced search does nothing.
---@type mapstruct.ReferenceSearch|nil
local active_search = nil

--- @Mapping-augmented `gr` for the field under the cursor. Unions references for the
--- symbol and (on a declaration) its sibling accessors, resolves each generated-impl usage
--- to the exact interface `@Mapping` (via its target sink), then opens a single SYNCHRONOUS
--- Snacks picker over lists we own: `@Mapping` declarations on top, then source/test
--- references (see `open_picker`). Defers to `opts.fallback` only when there is no jdtls
--- client / no symbol under the cursor. A search that is still active is cancelled first.
--- `opts.bufnr` / `opts.row` / `opts.col` must be the buffer and cursor of the current
--- window (their defaults): the symbol name is read with `<cword>` there.
---@param opts { bufnr?: integer, row?: integer, col?: integer, fallback?: fun(), scope?: "all"|"main"|"projectOnly" }
function M.find_references(opts)
    opts = opts or {}
    -- One search at a time: a new `gr` replaces the search that is still active, also when
    -- this call then defers to the fallback (which so never runs on a temporary scope).
    if active_search then
        active_search.cancel()
    end
    -- Explicit one-shot `java.search.scope` (`gR` / `gM`, see override_search_scope); unknown
    -- values are ignored.
    local scope = opts.scope
    if scope ~= nil and not SEARCH_SCOPES[scope] then
        vim.notify(
            ("[MapStruct] unknown java.search.scope %s (all | main | projectOnly)"):format(tostring(scope)),
            vim.log.levels.WARN
        )
        scope = nil
    end
    local scope_tag = scope and (" [" .. scope .. "]") or nil
    local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
    local row = opts.row or (vim.api.nvim_win_get_cursor(0)[1] - 1)
    local col = opts.col or vim.api.nvim_win_get_cursor(0)[2]
    local fallback = opts.fallback or function()
        Snacks.picker.lsp_references()
    end

    local field_name = vim.fn.expand("<cword>")

    local client = lsp_util.get_client_by_name("jdtls", { bufnr = bufnr })
    if not client or field_name == "" then
        fallback()
        return
    end

    -- `gr` on a *type* name (a class / record / interface / enum, or a reference to one)
    -- carries no MapStruct meaning — `@Mapping` paths address members, not types — so a
    -- type would otherwise drag in every mapper `@Mapping` line touching that type's fields.
    -- Defer to the plain reference search instead of augmenting. A scoped call must stay
    -- here, though (the scope switch needs our completion hook to restore the setting), so
    -- it runs the plain search itself: no sibling accessors, no @Mapping augmentation.
    -- Plain `gr` in a project file is such a scoped call when the `project_search_scope` option is
    -- set; in library code (or with the option off) it keeps the configured scope and defers.
    local project_scope = project_search_scope()
    local search_scope = scope or (project_scope and is_project_buffer(client, bufnr) and project_scope or nil)
    local augment = true
    if java_ts.is_type_symbol_at(bufnr, row, col) then
        if not search_scope then
            fallback()
            return
        end
        augment = false
    end

    local encoding = client.offset_encoding or "utf-16"
    local cur_file = vim.fs.normalize(vim.api.nvim_buf_get_name(bufnr))
    local cur_lnum = row + 1

    -- Search spinner: started here, always stopped exactly once — by `show` on the terminal
    -- result, by a failure report, by the watchdog if a jdtls request hangs / never returns,
    -- or by the next search that replaces this one — so it can never be left spinning.
    spinner.start("🔍 Searching references…", { id = SPINNER_ID })

    -- This search (see `active_search`): the state below lives until `end_search`.
    ---@type mapstruct.ReferenceSearch
    local search = {}
    active_search = search

    local open_requests = {} ---@type table<integer, boolean> ids of the jdtls requests without an answer yet
    -- Replaced by the real restore when the scope is switched, right before the requests.
    local restore_scope = function() end
    local spinner_stopped = false
    local watchdog = nil ---@type uv.uv_timer_t|nil

    --- Stop the spinner exactly once: `stop_fn` hides it or replaces it with a final message.
    ---@param stop_fn fun()
    local function finish_spinner(stop_fn)
        if spinner_stopped then
            return
        end
        spinner_stopped = true
        stop_fn()
    end

    --- Stop and close the watchdog timer, when there is one.
    local function stop_watchdog()
        if watchdog then
            watchdog:stop()
            watchdog:close()
            watchdog = nil
        end
    end

    --- (Re)start the watchdog with the full timeout: each phase of the search (the references
    --- requests, then the @Mapping lookups) gets its own. `on_timeout` runs at most once.
    ---@param on_timeout fun()
    local function arm_watchdog(on_timeout)
        stop_watchdog()
        local timer = vim.uv.new_timer()
        if not timer then
            return
        end
        watchdog = timer
        timer:start(
            SPINNER_TIMEOUT_MS,
            0,
            vim.schedule_wrap(function()
                -- Stopped or re-armed while this callback waited on the main loop: not ours any more.
                if watchdog ~= timer then
                    return
                end
                stop_watchdog()
                on_timeout()
            end)
        )
    end

    --- End this search (result shown, failure reported, or replaced by a new search): an answer
    --- that comes later does nothing, the jdtls requests that are still open are cancelled, the
    --- temporary scope is restored and the watchdog stops.
    local function end_search()
        if active_search == search then
            active_search = nil
        end
        for id in pairs(open_requests) do
            -- Best effort: a client that stopped, or a failing `LspRequest` autocmd, must not block us.
            pcall(client.cancel_request, client, id)
        end
        open_requests = {}
        restore_scope()
        stop_watchdog()
    end

    --- Replace this search by a newer one: end it without a result and hide its spinner.
    function search.cancel()
        end_search()
        finish_spinner(function()
            spinner.cancel({ id = SPINNER_ID })
        end)
    end

    --- Send a jdtls request of this search. `on_answer` runs on the main loop and only while the
    --- search is still active. The request id is kept until the answer comes, so that `end_search`
    --- can cancel what is still open.
    ---@param method string
    ---@param params table
    ---@param on_answer fun(err: lsp.ResponseError|nil, result: any)
    ---@param request_bufnr? integer
    ---@return boolean sent false when the request could not be sent (`on_answer` is then never called)
    local function request(method, params, on_answer, request_bufnr)
        local sent, request_id
        sent, request_id = client:request(method, params, function(err, result)
            vim.schedule(function()
                if request_id then
                    open_requests[request_id] = nil
                end
                if active_search == search then
                    on_answer(err, result)
                end
            end)
        end, request_bufnr)
        if sent and request_id then
            open_requests[request_id] = true
        end
        return sent and true or false
    end

    -- Watchdog of the references phase, armed BEFORE the scope switch so that the scope is
    -- restored also when a later step of this function fails. jdtls can still be at work
    -- (a search on `all` takes minutes on a large classpath), so this timeout does not end the
    -- search: a late answer still opens the picker, and a new `gr` cancels it. Only the spinner
    -- stops, and the scope goes back: jdtls reads it per sub-search, so what is still to run
    -- then uses the configured scope.
    arm_watchdog(function()
        restore_scope()
        finish_spinner(function()
            spinner.stop(false, "Reference search timed out", { id = SPINNER_ID, timeout = 3000 })
        end)
    end)

    --- Every terminal result funnels through here: end the search, stop the spinner (once),
    --- then open the picker (or its "No references found" notice).
    ---@param mapping_items snacks.picker.finder.Item[]
    ---@param native_items snacks.picker.finder.Item[]
    local function show(mapping_items, native_items)
        end_search()
        finish_spinner(function()
            spinner.cancel({ id = SPINNER_ID })
        end)
        open_picker(mapping_items, native_items, scope_tag)
    end

    --- Resolve the (unioned) reference locations: build the native items, then map each
    --- generated-impl reference to the exact interface @Mapping via its target sink. A lookup
    --- that fails or hangs is logged and skipped: the references always reach the picker.
    ---@param locations lsp.Location[]
    ---@param names table<string, boolean> field + accessor tokens, used to highlight the word in @Mapping lines
    local function process(locations, names)
        -- Native reference items: drop the cursor's own location (Snacks
        -- `include_current = false` behaviour) and dedup by file:line. `native_end_pos`
        -- gives the symbol span so the preview highlights the word, not just the line.
        local native_items, seen_native = {}, {}
        for _, qf in ipairs(vim.lsp.util.locations_to_items(locations, encoding)) do
            if not is_current_location(qf, cur_file, cur_lnum) then
                local key = qf.filename .. ":" .. qf.lnum
                if not seen_native[key] then
                    seen_native[key] = true
                    table.insert(
                        native_items,
                        make_item(qf.filename, qf.lnum, (qf.col or 1) - 1, qf.text, native_end_pos(qf))
                    )
                end
            end
        end

        -- Candidate `*Impl` reference positions grouped by file (cheap URI prefilter;
        -- content qualification + parent @Mapper gate happen per file below). We keep
        -- every position, not just the file, because each anchors a per-method sink
        -- resolution on the impl buffer (which mapping method + which target setter).
        local impl_refs, impl_uris = {}, {}
        for _, loc in ipairs(locations) do
            local uri = loc.uri or loc.targetUri
            local range = loc.range or loc.targetSelectionRange or loc.targetRange
            if uri and range and candidate_impl_uri(uri) then
                if not impl_refs[uri] then
                    impl_refs[uri] = {}
                    table.insert(impl_uris, uri)
                end
                table.insert(impl_refs[uri], { line = range.start.line, character = range.start.character })
            end
        end

        log.debug("references:", #locations, "impl candidates:", #impl_uris, "field:", field_name)

        -- No candidate impl usage (or augmentation off for a type symbol): plain references.
        if #impl_uris == 0 or not augment then
            show({}, native_items)
            return
        end

        -- Fan out one mapper-type lookup per impl (pending-counter join, per jdtls-util
        -- pattern). Per impl we resolve the interface type once, gate on @Mapper, then
        -- keep only the @Mapping lines its reference sinks point at.
        local mapping_items, seen_mapping = {}, {}
        local pending = #impl_uris
        -- Set when a helper walk hit MAX_DEPTH: some deeply-nested mapping may be missing,
        -- so we tell the user rather than silently dropping it.
        local depth_truncated = false

        --- Show the references with the @Mapping lines collected so far (all of them, unless the
        --- watchdog cut the lookups short).
        local function finish()
            if depth_truncated then
                vim.notify(
                    ("[MapStruct] Some deeply-nested mappings may be missing (path nesting deeper than %d levels)"):format(
                        reference_resolver.MAX_DEPTH
                    ),
                    vim.log.levels.WARN
                )
            end
            show(mapping_items, native_items)
        end

        --- One impl is done. Runs exactly once per impl (see the loop below), so a failed
        --- definition lookup or a not-yet-materialized jdt:// buffer can never leave `pending`
        --- above zero and the picker unshown.
        local function step_done()
            pending = pending - 1
            if pending == 0 then
                finish()
            end
        end

        --- Add the @Mapping lines of one impl: the mapper type that the definition request found
        --- must be a MapStruct `@Mapper`; then only the lines that match the resolved sinks count.
        ---@param impl_uri string
        ---@param sinks table[] descriptors from reference_resolver.resolve_sinks
        ---@param def_result any result of textDocument/definition on the impl's supertype
        local function add_mapping_items(impl_uri, sinks, def_result)
            local iface = first_location(def_result)
            if not iface then
                return
            end
            local ibuf = vim.uri.to_buf(iface.uri)
            vim.fn.bufload(ibuf)
            if not declares_mapper(ibuf) then
                log.debug("supertype not @Mapper, skipping:", iface.uri)
                return
            end
            log.debug("impl", impl_uri, "-> @Mapper", iface.uri)
            local iface_file = vim.uri.to_fname(iface.uri)
            for _, mp in ipairs(reference_resolver.mappings_for_sinks(ibuf, sinks, names)) do
                local dedup_key = iface.uri .. ":" .. mp.lnum
                if not seen_mapping[dedup_key] then
                    seen_mapping[dedup_key] = true
                    -- Highlight the matched word (source/target segment) when the resolver
                    -- located it; else the line.
                    local pos_col = mp.hl_start or mp.col
                    local end_pos = mp.hl_end and { mp.lnum, mp.hl_end } or nil
                    table.insert(mapping_items, make_item(iface_file, mp.lnum, pos_col, mp.text, end_pos))
                end
            end
        end

        --- Start the @Mapping lookup of one candidate impl. Only a file that passes the
        --- "generated impl" check is loaded into a buffer. From each of its references we
        --- resolve the enclosing @Override mapping method + target sink (climbing private
        --- helper methods that override nothing), then ask jdtls for the mapper type in the
        --- impl's supertype clause (works past private helpers).
        ---@param impl_uri string
        ---@return boolean started true when the definition request is out: its answer calls `step_done`
        local function start_mapping_lookup(impl_uri)
            if not qualifies_as_generated_impl(impl_uri) then
                return false
            end
            local mbuf = vim.uri.to_buf(impl_uri)
            vim.fn.bufload(mbuf)
            local pos = mapper_impl_supertype_pos(mbuf)
            if not pos then
                -- Not the generated shape (no `*Impl` class with a supertype clause).
                return false
            end
            local sinks = {}
            for _, ref in ipairs(impl_refs[impl_uri]) do
                local part, truncated = reference_resolver.resolve_sinks(mbuf, ref.line, ref.character)
                vim.list_extend(sinks, part)
                depth_truncated = depth_truncated or truncated
            end
            if #sinks == 0 then
                return false
            end
            return request("textDocument/definition", {
                textDocument = { uri = impl_uri },
                position = { line = pos.row, character = pos.col },
            }, function(_, def_result)
                local ok, err = pcall(add_mapping_items, impl_uri, sinks, def_result)
                if not ok then
                    log.warn("@Mapping lookup failed for", impl_uri, ":", err)
                end
                step_done()
            end)
        end

        -- The @Mapping lookups get their own timeout. The references are complete at this
        -- point, so when a lookup hangs they are shown with the @Mapping lines found so far.
        arm_watchdog(function()
            log.warn("@Mapping lookup timed out; impls still open:", pending)
            finish()
            vim.notify(
                "[MapStruct] Reference search timed out while it resolved the @Mapping lines: some may be missing",
                vim.log.levels.WARN
            )
        end)

        -- An error in the work for one impl (a failing autocmd while its buffer loads, a
        -- treesitter error, …) must not cost the references: log it and count the impl as done.
        -- `step_done` runs here exactly when no definition answer will call it.
        for _, impl_uri in ipairs(impl_uris) do
            local ok, started = pcall(start_mapping_lookup, impl_uri)
            if not ok then
                log.warn("@Mapping lookup failed for", impl_uri, ":", started)
            end
            if not (ok and started) then
                step_done()
            end
        end
    end

    -- Union references for the symbol under the cursor AND, when the cursor is on the
    -- declaration of a field / accessor, its sibling field/accessors (get/set/is + record
    -- accessor) declared in the SAME enclosing type. MapStruct emits accessor-based code, so
    -- `gr` on a bare field can otherwise miss the generated usages; querying the siblings
    -- makes it work regardless of which declaration you invoke on. On a usage, a parameter
    -- or a local variable there are no siblings (the members of the enclosing type are not
    -- related to that symbol), so only the cursor position is searched. The resolver never
    -- returns the member under the cursor, so no position is searched twice.
    local names = reference_resolver.property_sibling_names(field_name)
    local positions = augment and reference_resolver.sibling_declaration_positions(bufnr, row, col, names) or {}
    table.insert(positions, 1, { line = row, character = col })

    local doc_params = vim.lsp.util.make_text_document_params(bufnr)
    local all_locations, seen_loc = {}, {}
    local pending_refs = #positions
    -- Messages of failed `textDocument/references` requests (e.g. a jdtls `Internal
    -- error` while it resolves a library's attached sources). A failed request simply
    -- yields no locations, so without this the user would read "No references found"
    -- for a search that actually broke; report_request_errors surfaces them instead.
    local ref_errors = {}

    --- Add the locations of one references answer to the union (deduplicated by position).
    ---@param locs lsp.Location[]|nil
    local function collect(locs)
        for _, loc in ipairs(locs or {}) do
            local uri = loc.uri or loc.targetUri
            local range = loc.range or loc.targetSelectionRange or loc.targetRange
            if uri and range then
                local key = uri .. ":" .. range.start.line .. ":" .. range.start.character
                if not seen_loc[key] then
                    seen_loc[key] = true
                    all_locations[#all_locations + 1] = loc
                end
            end
        end
    end

    --- Surface failed references requests. With no location at all the failure ends the
    --- search and replaces the spinner (and the misleading "No references found"); with
    --- partial results a warning is shown and the picker still opens.
    ---@return boolean fatal true when there is nothing to show
    local function report_request_errors()
        if #ref_errors == 0 then
            return false
        end
        local distinct, seen_err = {}, {}
        for _, e in ipairs(ref_errors) do
            if not seen_err[e] then
                seen_err[e] = true
                distinct[#distinct + 1] = e
            end
        end
        local fatal = #all_locations == 0
        local msg = ("[MapStruct] Reference search %s: jdtls failed %d of %d references request(s): %s\nServer trace: %s"):format(
            fatal and "failed" or "incomplete",
            #ref_errors,
            #positions,
            table.concat(distinct, "; "),
            vim.fn.fnamemodify(vim.lsp.log.get_filename(), ":~")
        )
        if not fatal then
            vim.notify(msg, vim.log.levels.WARN)
            return false
        end
        end_search()
        if spinner_stopped then
            -- Watchdog already stopped the spinner (late answer): plain notification.
            vim.notify(msg, vim.log.levels.ERROR)
        else
            finish_spinner(function()
                spinner.stop(false, msg, { id = SPINNER_ID, timeout = 10000 })
            end)
        end
        return true
    end

    --- Every references request has its answer: the scope goes back, then the union is resolved.
    local function on_refs_done()
        restore_scope()
        if report_request_errors() then
            return
        end
        if #all_locations == 0 then
            show({}, {})
            return
        end
        process(all_locations, names)
    end

    --- One references request is done (answered, failed, or not sent).
    local function step_ref()
        pending_refs = pending_refs - 1
        if pending_refs == 0 then
            on_refs_done()
        end
    end

    -- The scope switch comes last, right before the requests: the watchdog is already armed,
    -- and `end_search` restores the scope on every other way out.
    restore_scope = override_search_scope(client, search_scope)

    -- One references request per position; join on a pending counter, then resolve the union
    -- once. A request that fails to send still decrements (scheduled, after the loop) so the
    -- join — and the spinner — can never stall.
    for _, qp in ipairs(positions) do
        local sent = request("textDocument/references", {
            textDocument = doc_params,
            position = { line = qp.line, character = qp.character },
            context = { includeDeclaration = true },
        }, function(err, locations)
            if err then
                local msg = err.message or vim.inspect(err)
                log.warn(
                    "references request failed:",
                    msg,
                    "code:",
                    tostring(err.code),
                    "at",
                    qp.line .. ":" .. qp.character
                )
                ref_errors[#ref_errors + 1] = msg
            end
            collect(locations)
            step_ref()
        end, bufnr)
        if not sent then
            ref_errors[#ref_errors + 1] = "request could not be sent to jdtls"
            vim.schedule(function()
                if active_search == search then
                    step_ref()
                end
            end)
        end
    end
end

return M
