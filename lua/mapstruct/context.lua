-- Context Parser for MapStruct Completion using Treesitter
-- Extracts class name and path expression from the current buffer

local log = require("reef.log").new({ name = "MapStruct.Context", filename = "mapstruct.nvim.log" })

local M = {}

-- Cache TTL (time to live) in seconds - 5 minutes
local CACHE_TTL = 300

-- Cleanup interval in milliseconds - run cleanup every 60 seconds
local CLEANUP_INTERVAL_MS = 60000

-- Upper bound (ms) on a single async warm step in get_completion_context_async. A warm
-- primitive that never calls its `done` callback (e.g. a jdtls `request` that is never
-- answered — unlike `request_sync` it carries no timeout) would otherwise leave blink's
-- async completion task unresolved and strand the menu on "Loading..." forever. Matches
-- the 5000ms that the blocking `request_sync` path used, so a slow-but-valid JDTLS still
-- resolves. Real warms complete well under a second.
local WARM_TIMEOUT_MS = 5000

-- Timeout (ms) of one blocking `workspace/symbol` lookup of the sync resolver (goto/debug).
local SYMBOL_LOOKUP_TIMEOUT_MS = 5000

-- How long (ms) a negative jdtls readiness answer is reused. The readiness check of reef can
-- block on a synchronous jdtls round-trip; while jdtls is not ready, this bound keeps that
-- round-trip to one per buffer in this window instead of one per completion request.
local JDTLS_NOT_READY_TTL_MS = 2000

-- Cache for method parameters: cache key -> {value, last_used}
-- The key holds the buffer name, the type imports of the buffer and the method signature as
-- written in the source (see generate_method_cache_key), so two files, or one file before and
-- after an import change, never share an entry.
local method_params_cache = {}

-- Cache of FQNs verified via JDTLS workspace/symbol.
-- Key is the candidate FQN itself (e.g. "com.example.Foo"), so entries are safe to share
-- across buffers with different imports. Stores { exists = boolean, last_used = ts }.
-- `exists = false` records a candidate that jdtls answered for without a match, so the resolver
-- does not ask again; legacy entries with no `exists` field are treated as present. A lookup
-- that FAILED (LSP error, request not sent, timeout) proves nothing and writes no entry.
local verified_fqn_cache = {}

-- Time (vim.uv.hrtime) of the last negative jdtls readiness answer: bufnr -> ns.
local jdtls_not_ready_at = {}

-- When true, the one main-loop-blocking resolution primitive (resolve_type_fqn's
-- workspace/symbol request_sync) must NOT block. Instead, on a cache miss it raises a
-- `{ __mapstruct_warm = fn }` error which the async driver (resolve_context_async) catches,
-- warms off the hot path, then replays. This keeps blink's completion context id from
-- advancing mid-request (which stranded the loading menu). Sync callers (goto/debug) leave it
-- false and block as before. Only the driver writes it, and it restores the previous value.
local resolve_cache_only = false

-- Wildcard candidates whose jdtls lookup FAILED during the async request whose resolver pass is
-- running: candidate FQN -> true. One table per request, owned by the driver and set together
-- with `resolve_cache_only`; nil outside an async pass. It only stops the replays of that
-- request from asking again for a candidate that verified_fqn_cache has no entry for.
local failed_lookups = nil

-- Timer handle for cleanup scheduler
local cleanup_timer = nil

-- Clean expired cache entries (entries not used for more than CACHE_TTL seconds)
local function cleanup_cache(cache, cache_name)
    local current_time = os.time()
    local removed_count = 0

    for key, entry in pairs(cache) do
        if entry.last_used and (current_time - entry.last_used) > CACHE_TTL then
            cache[key] = nil
            removed_count = removed_count + 1
        end
    end

    if removed_count > 0 then
        log.info(string.format("Cleaned %d expired entries from %s cache", removed_count, cache_name))
    end
end

--- Remove the expired entries of all caches (the periodic cleanup).
local function cleanup_all_caches()
    cleanup_cache(method_params_cache, "method_params")
    cleanup_cache(verified_fqn_cache, "verified_fqn")

    -- A negative readiness answer is only reused for JDTLS_NOT_READY_TTL_MS; drop the old ones
    -- (e.g. of buffers that are gone) so that the table cannot grow.
    local now = vim.uv.hrtime()
    for bufnr, answered_at in pairs(jdtls_not_ready_at) do
        if (now - answered_at) >= JDTLS_NOT_READY_TTL_MS * 1e6 then
            jdtls_not_ready_at[bufnr] = nil
        end
    end
end

-- Start automatic cache cleanup timer
local function start_cleanup_timer()
    if cleanup_timer then
        return -- Timer already running
    end

    cleanup_timer = vim.fn.timer_start(CLEANUP_INTERVAL_MS, function()
        cleanup_all_caches()
        log.debug("Automatic cache cleanup completed")
    end, { ["repeat"] = -1 }) -- -1 means repeat indefinitely

    log.info(string.format("Cache cleanup timer started (interval: %dms)", CLEANUP_INTERVAL_MS))
end

-- Stop automatic cache cleanup timer
local function stop_cleanup_timer()
    if cleanup_timer then
        vim.fn.timer_stop(cleanup_timer)
        cleanup_timer = nil
        log.info("Cache cleanup timer stopped")
    end
end

-- Set log level for this module
function M.set_log_level(level)
    log.set_level(level)
end

-- Clear the method parameters cache
function M.clear_method_params_cache()
    method_params_cache = {}
    log.info("Method parameters cache cleared")
end

-- Clear the verified FQN cache
function M.clear_wildcard_cache()
    verified_fqn_cache = {}
    log.info("Verified FQN cache cleared")
end

--- Clear all caches (method parameters, verified FQNs and the negative jdtls readiness answers).
function M.clear_all_caches()
    method_params_cache = {}
    verified_fqn_cache = {}
    jdtls_not_ready_at = {}
    log.info("All caches cleared")
end

-- Stop the automatic cleanup timer (for testing or shutdown)
function M.stop_cleanup_timer()
    stop_cleanup_timer()
end

-- Start/restart the automatic cleanup timer
function M.start_cleanup_timer()
    start_cleanup_timer()
end

-- Manually trigger cache cleanup (useful for testing)
function M.cleanup_now()
    cleanup_all_caches()
    log.info("Manual cache cleanup triggered")
end

--- Check whether jdtls is ready for the buffer (the definition of "ready" is reef's).
--- A positive answer is cached by reef. A negative answer is reused here for
--- JDTLS_NOT_READY_TTL_MS, because reef's check can block on a synchronous jdtls round-trip
--- and the completion path calls it on every request.
---@param bufnr integer
---@return boolean
local function is_jdtls_ready(bufnr)
    local answered_at = jdtls_not_ready_at[bufnr]
    if answered_at and (vim.uv.hrtime() - answered_at) < JDTLS_NOT_READY_TTL_MS * 1e6 then
        return false
    end

    if require("reef.java.classpath").is_jdtls_ready(bufnr) then
        jdtls_not_ready_at[bufnr] = nil
        return true
    end

    jdtls_not_ready_at[bufnr] = vim.uv.hrtime()
    return false
end

-- Get the Treesitter node at cursor position
local function get_node_at_cursor(bufnr, row, col)
    local parser = vim.treesitter.get_parser(bufnr, "java")
    if not parser then
        return nil
    end

    local tree = parser:parse()[1]
    if not tree then
        return nil
    end

    local root = tree:root()
    return root:descendant_for_range(row, col, row, col)
end

-- Find parent node of specific type
local function find_parent_node(node, node_type)
    if not node then
        return nil
    end

    local current = node
    while current do
        if current:type() == node_type then
            return current
        end
        current = current:parent()
    end

    return nil
end

-- Get text from a node
local function get_node_text(node, bufnr)
    if not node then
        return nil
    end
    return vim.treesitter.get_node_text(node, bufnr)
end

-- Extract the path expression from a string literal node
local function extract_path_from_string(node, bufnr, cursor_col)
    if not node or node:type() ~= "string_literal" then
        return nil
    end

    local text = get_node_text(node, bufnr)
    if not text then
        return nil
    end

    -- Remove quotes
    text = text:gsub('^"', ""):gsub('"$', "")

    -- Get cursor position relative to the string
    local start_row, start_col = node:start()
    local relative_col = cursor_col - start_col - 1 -- -1 for opening quote

    -- Extract the path up to cursor position
    local path_before_cursor = text:sub(1, relative_col)

    -- If cursor is after a dot, return the full path including the dot
    if path_before_cursor:match("%.$") then
        return path_before_cursor
    end

    -- Otherwise, remove the partial field being typed after the last dot
    local last_dot_pos = path_before_cursor:match("^(.*)%.")
    if last_dot_pos then
        return last_dot_pos .. "."
    end

    -- If no dot, we're at the beginning
    return ""
end

-- Check if node is a descendant of parent
local function is_descendant_of(node, parent)
    if not node or not parent then
        return false
    end

    local current = node
    while current do
        if current:id() == parent:id() then
            return true
        end
        current = current:parent()
    end

    return false
end

--- Find the `source` or `target` element of the @Mapping/@ValueMapping annotation around a node.
--- Returns the value node only if the given node is actually inside that value.
---@param node TSNode
---@param element_name string "source" or "target"
---@param bufnr integer buffer that owns the node
---@return TSNode|nil value_node
---@return TSNode|nil annotation
---@return boolean|nil is_value_mapping
local function find_annotation_element(node, element_name, bufnr)
    -- Navigate up to annotation node
    local annotation = find_parent_node(node, "annotation")
    if not annotation then
        return nil, nil
    end

    -- Check if it's a @Mapping or @ValueMapping annotation
    local name_node = annotation:field("name")[1]
    if not name_node then
        return nil, nil
    end

    local annotation_name = get_node_text(name_node, bufnr)
    if not annotation_name or not annotation_name:match("Mapping") then
        return nil, nil
    end

    -- Determine annotation type (Mapping or ValueMapping)
    local is_value_mapping = annotation_name:match("ValueMapping") ~= nil

    -- Find the arguments node
    local arguments = annotation:field("arguments")[1]
    if not arguments then
        return nil, nil
    end

    -- Iterate through annotation elements to find source/target
    for child in arguments:iter_children() do
        if child:type() == "element_value_pair" then
            local key_node = child:field("key")[1]
            if key_node then
                local key = get_node_text(key_node, bufnr)

                -- Check if this is the element we're looking for AND the node is inside it
                if key == element_name then
                    local value_node = child:field("value")[1]
                    -- Only return if the node is actually a descendant of this value
                    if value_node and is_descendant_of(node, value_node) then
                        return value_node, annotation, is_value_mapping
                    end
                end
            end
        end
    end

    return nil, annotation
end

-- Find the method declaration containing the annotation
local function find_method_declaration(annotation_node)
    if not annotation_node then
        return nil
    end

    -- Navigate up to find method_declaration
    local method = find_parent_node(annotation_node, "method_declaration")
    if not method then
        return nil
    end

    return method
end

-- Get the mapper class name from the file
local function get_mapper_class_info(bufnr)
    local parser = vim.treesitter.get_parser(bufnr, "java")
    if not parser then
        return nil, nil
    end

    local tree = parser:parse()[1]
    if not tree then
        return nil, nil
    end

    local root = tree:root()

    -- Find package declaration
    local package_name = nil
    local query_str = [[
        (package_declaration
            (scoped_identifier) @package)
    ]]
    local ok, query = pcall(vim.treesitter.query.parse, "java", query_str)
    if ok then
        for id, node in query:iter_captures(root, bufnr, 0, -1) do
            if query.captures[id] == "package" then
                package_name = get_node_text(node, bufnr)
                break
            end
        end
    end

    -- Find interface/class declaration
    local class_name = nil
    query_str = [[
        (interface_declaration
            name: (identifier) @name)
        (class_declaration
            name: (identifier) @name)
    ]]
    ok, query = pcall(vim.treesitter.query.parse, "java", query_str)
    if ok then
        for id, node in query:iter_captures(root, bufnr, 0, -1) do
            if query.captures[id] == "name" then
                class_name = get_node_text(node, bufnr)
                break
            end
        end
    end

    return package_name, class_name
end

-- Node types of a method parameter: a normal one, and a varargs one (`Type... name`).
local PARAMETER_NODE_TYPES = { formal_parameter = true, spread_parameter = true }

--- Return the type node and the name node of one method parameter node (see PARAMETER_NODE_TYPES).
--- A `formal_parameter` has `type` and `name` fields. A `spread_parameter` has no fields: its
--- type is the first named child after the optional `modifiers`, and its name is inside a
--- `variable_declarator`.
---@param param_node TSNode
---@return TSNode|nil type_node
---@return TSNode|nil name_node
---@return boolean is_varargs
local function get_parameter_nodes(param_node)
    if param_node:type() == "formal_parameter" then
        return param_node:field("type")[1], param_node:field("name")[1], false
    end

    local type_node, name_node = nil, nil
    for child in param_node:iter_children() do
        local child_type = child:type()
        if child_type == "variable_declarator" then
            name_node = child:field("name")[1]
        elseif not type_node and child:named() and child_type ~= "modifiers" then
            type_node = child
        end
    end
    return type_node, name_node, true
end

--- Find the parameters of a method that have @MappingTarget, using Treesitter (fast!).
---@param method_node TSNode|nil
---@param bufnr integer
---@return table<string, boolean> mapping_target_params param_name -> true
local function get_mapping_target_params(method_node, bufnr)
    local mapping_target_params = {}

    if not method_node then
        log.warn("get_mapping_target_params: method_node is nil")
        return mapping_target_params
    end

    local params = method_node:field("parameters")[1]
    if not params then
        log.debug("get_mapping_target_params: no parameters field")
        return mapping_target_params
    end

    log.debug("get_mapping_target_params: checking parameters...")

    -- Check each parameter for @MappingTarget annotation
    for child in params:iter_children() do
        if PARAMETER_NODE_TYPES[child:type()] then
            -- Get parameter name
            local _, name_node = get_parameter_nodes(child)
            if name_node then
                local param_name = get_node_text(name_node, bufnr)
                log.debug(string.format("  Checking param: %s", param_name))

                local has_mapping_target = false

                -- Check all children - the annotation is in a child of type "modifiers"
                for param_child in child:iter_children() do
                    if param_child:type() == "modifiers" then
                        local modifiers_text = get_node_text(param_child, bufnr)
                        log.debug(string.format("    Found modifiers: '%s'", modifiers_text or "nil"))
                        if modifiers_text and modifiers_text:match("@MappingTarget") then
                            has_mapping_target = true
                            break
                        end
                    end
                end

                if has_mapping_target then
                    mapping_target_params[param_name] = true
                    log.info("✓ Found @MappingTarget on parameter:", param_name)
                else
                    log.debug("    No @MappingTarget found")
                end
            end
        end
    end

    log.info(
        string.format("get_mapping_target_params: found %d @MappingTarget params", vim.tbl_count(mapping_target_params))
    )

    return mapping_target_params
end

--- Extract the method signature from Treesitter, as written in the source.
--- A varargs parameter (`Type... name`) gets the array type `Type[]`.
---@param method_node TSNode|nil
---@param bufnr integer
---@return string|nil return_type
---@return { type: string, name: string }[] params_array
local function extract_method_signature_from_treesitter(method_node, bufnr)
    if not method_node then
        return nil, {}
    end

    -- Extract return type
    local return_type = "void"
    local type_node = method_node:field("type")[1]
    if type_node then
        return_type = get_node_text(type_node, bufnr)
    end

    -- Extract parameters with types and names
    local params_array = {}
    local params = method_node:field("parameters")[1]
    if params then
        for child in params:iter_children() do
            if PARAMETER_NODE_TYPES[child:type()] then
                local param_type_node, param_name_node, is_varargs = get_parameter_nodes(child)

                if param_type_node and param_name_node then
                    local param_type = get_node_text(param_type_node, bufnr)
                    if is_varargs then
                        param_type = param_type .. "[]"
                    end
                    local param_name = get_node_text(param_name_node, bufnr)
                    table.insert(params_array, { type = param_type, name = param_name })
                end
            end
        end
    end

    return return_type, params_array
end

--- Build the key of method_params_cache.
--- The resolved types depend on the file (package, nested types) and on its imports, not only on
--- the signature text, so all three are in the key. Three lines:
--- "bufferName", "imports", "methodName|ReturnType|param1Type:param1Name,param2Type:param2Name".
---@param bufnr integer
---@param imports_fingerprint string third result of get_imports_from_source
---@param method_name string
---@param return_type string|nil
---@param params_array { type: string, name: string }[]
---@return string
local function generate_method_cache_key(bufnr, imports_fingerprint, method_name, return_type, params_array)
    local buffer_name = vim.api.nvim_buf_get_name(bufnr)
    if buffer_name == "" then
        buffer_name = "buffer:" .. bufnr
    end

    local param_parts = {}
    for _, p in ipairs(params_array) do
        table.insert(param_parts, p.type .. ":" .. p.name)
    end
    local params_str = table.concat(param_parts, ",")
    local signature = method_name .. "|" .. (return_type or "void") .. "|" .. params_str
    return buffer_name .. "\n" .. imports_fingerprint .. "\n" .. signature
end

-- Node types of a type declaration. In Java, every import is before the first top-level one.
local TYPE_DECLARATION_NODE_TYPES = {
    class_declaration = true,
    interface_declaration = true,
    enum_declaration = true,
    record_declaration = true,
    annotation_type_declaration = true,
}

--- Read the type imports of the buffer.
--- Static imports are skipped: they import members, and the resolver looks up types only.
--- This runs on every request (the imports are part of the method cache key), so it scans only
--- the header of the file, up to the first top-level type declaration.
---@param bufnr integer
---@return table<string, string> direct_imports simple name -> FQN
---@return string[] wildcard_imports packages of the `import pkg.*;` lines, in source order
---@return string fingerprint the type imports in source order (part of the method cache key)
local function get_imports_from_source(bufnr)
    local parser = vim.treesitter.get_parser(bufnr, "java")
    if not parser then
        return {}, {}, ""
    end

    local tree = parser:parse()[1]
    if not tree then
        return {}, {}, ""
    end

    local root = tree:root()
    local direct_imports = {}
    local wildcard_imports = {}
    local import_texts = {}

    -- Scan up to the row on which the first top-level type declaration starts (end-exclusive
    -- row). A syntax error can hide that declaration (it is then not a child of the root):
    -- `stop_row` stays nil and the whole buffer is scanned.
    local stop_row = nil
    for child in root:iter_children() do
        if TYPE_DECLARATION_NODE_TYPES[child:type()] then
            stop_row = child:start() + 1
            break
        end
    end

    -- Get the header lines to read the import statements
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, stop_row or -1, false)

    -- Query for import statements
    local query_str = [[
        (import_declaration) @import_decl
    ]]

    local ok, query = pcall(vim.treesitter.query.parse, "java", query_str)
    if not ok then
        return {}, {}, ""
    end

    for id, node in query:iter_captures(root, bufnr, 0, stop_row) do
        if query.captures[id] == "import_decl" then
            local start_row = node:start()
            local import_line = lines[start_row + 1]

            if import_line then
                -- Extract import statement using pattern matching
                local import_text = import_line:match("import%s+([^;]+);")

                if import_text and not import_text:match("^static%s") then
                    table.insert(import_texts, import_text)

                    if import_text:match("%*$") then
                        -- Wildcard import: remove .*
                        local package = import_text:gsub("%.%*$", "")
                        table.insert(wildcard_imports, package)
                        log.debug("Found wildcard import:", package)
                    else
                        -- Direct import: extract simple name and FQN. An import that is still
                        -- being typed ("import com.example.;") has no simple name: ignore it.
                        local simple_name = import_text:match("([^%.]+)$")
                        if simple_name then
                            direct_imports[simple_name] = import_text
                            log.debug("Found direct import:", simple_name, "->", import_text)
                        end
                    end
                end
            end
        end
    end

    return direct_imports, wildcard_imports, table.concat(import_texts, ";")
end

-- Common java.lang types mapping
local JAVA_LANG_TYPES = {
    String = "java.lang.String",
    Object = "java.lang.Object",
    Integer = "java.lang.Integer",
    Long = "java.lang.Long",
    Double = "java.lang.Double",
    Float = "java.lang.Float",
    Boolean = "java.lang.Boolean",
    Character = "java.lang.Character",
    Byte = "java.lang.Byte",
    Short = "java.lang.Short",
    StringBuilder = "java.lang.StringBuilder",
    StringBuffer = "java.lang.StringBuffer",
    Class = "java.lang.Class",
    System = "java.lang.System",
    Math = "java.lang.Math",
    Exception = "java.lang.Exception",
    RuntimeException = "java.lang.RuntimeException",
    Thread = "java.lang.Thread",
    Runnable = "java.lang.Runnable",
    Throwable = "java.lang.Throwable",
    Error = "java.lang.Error",
    Enum = "java.lang.Enum",
    Number = "java.lang.Number",
    Comparable = "java.lang.Comparable",
    CharSequence = "java.lang.CharSequence",
    Iterable = "java.lang.Iterable",
    Override = "java.lang.Override",
    Deprecated = "java.lang.Deprecated",
    SuppressWarnings = "java.lang.SuppressWarnings",
}

-- Maps the simple name of every type declaration NESTED inside another type in this
-- buffer (e.g. a MapStruct mapper's own @Builder record used as a method parameter
-- type) to the dot-joined simple names of ALL its enclosing types, outermost first
-- (e.g. "Mapper.A.B" for a type "Target" declared three levels deep inside
-- Mapper > A > B). A class never imports its own nested types -- they are already in
-- scope -- so a bare reference to one has no entry in direct_imports and would
-- otherwise fall through to the wildcard-imports/same-package guesses in
-- resolve_type_fqn, which (incorrectly) treat it as a top-level class in the mapper's
-- package. Walking the full ancestor chain (rather than assuming one level) keeps this
-- correct regardless of nesting depth.
local function get_nested_type_names(bufnr)
    local parser = vim.treesitter.get_parser(bufnr, "java")
    if not parser then
        return {}
    end

    local tree = parser:parse()[1]
    if not tree then
        return {}
    end

    local query_str = [[
        [
            (class_declaration name: (identifier) @name)
            (interface_declaration name: (identifier) @name)
            (enum_declaration name: (identifier) @name)
            (record_declaration name: (identifier) @name)
        ]
    ]]
    local ok, query = pcall(vim.treesitter.query.parse, "java", query_str)
    if not ok then
        return {}
    end

    local nested = {}
    for id, node in query:iter_captures(tree:root(), bufnr, 0, -1) do
        if query.captures[id] == "name" then
            local decl = node:parent()
            local chain = {}
            local current = decl and decl:parent()
            while current do
                local current_type = current:type()
                if current_type == "class_body" or current_type == "interface_body" or current_type == "enum_body" then
                    local owner = current:parent()
                    local owner_name = owner and owner:field("name")[1]
                    if owner_name then
                        table.insert(chain, 1, get_node_text(owner_name, bufnr))
                    end
                    current = owner and owner:parent()
                else
                    current = current:parent()
                end
            end

            if #chain > 0 then
                nested[get_node_text(node, bufnr)] = table.concat(chain, ".")
            end
        end
    end

    return nested
end

-- Java primitive type names (and `void`): they resolve to themselves.
local PRIMITIVE_TYPES = {
    void = true,
    int = true,
    boolean = true,
    byte = true,
    short = true,
    long = true,
    float = true,
    double = true,
    char = true,
}

--- Check whether a `workspace/symbol` answer contains the type `package.simple_name`.
--- jdtls can answer with several symbols (e.g. Person, PersonAnother): only an exact match counts.
--- `symbol.name` is the simple class name, `symbol.containerName` the package (or the outer class).
---@param symbols table[]
---@param candidate { fqn: string, package: string }
---@param simple_name string
---@return boolean
local function symbols_contain_type(symbols, candidate, simple_name)
    for _, symbol in ipairs(symbols) do
        local symbol_fqn = symbol.name
        if symbol.containerName and symbol.containerName ~= "" then
            symbol_fqn = symbol.containerName .. "." .. symbol.name
        end

        if
            symbol_fqn == candidate.fqn or (symbol.name == simple_name and symbol.containerName == candidate.package)
        then
            return true
        end
    end

    return false
end

--- Record the answer of one `workspace/symbol` lookup of a wildcard candidate in verified_fqn_cache.
--- The blocking and the async lookup share it. Only a successful answer is cached, with or
--- without a match. A failed lookup proves nothing, so it writes no entry.
---@param candidate { fqn: string, package: string }
---@param simple_name string
---@param err any error of the lookup; nil for a successful answer
---@param symbols any result of the answer: a list, or nil when jdtls found nothing
---@return boolean|nil exists nil when the lookup failed
local function record_symbol_answer(candidate, simple_name, err, symbols)
    if err then
        log.warn("workspace/symbol lookup failed for:", candidate.fqn, "error:", err)
        return nil
    end

    local exists = type(symbols) == "table" and symbols_contain_type(symbols, candidate, simple_name)
    verified_fqn_cache[candidate.fqn] = { exists = exists, last_used = os.time() }
    log.debug("Verified wildcard candidate:", candidate.fqn, "exists:", exists)
    return exists
end

--- Look up one wildcard candidate with a blocking `workspace/symbol` request (sync resolver only).
---@param jdtls_client vim.lsp.Client
---@param bufnr integer
---@param candidate { fqn: string, package: string }
---@param simple_name string
---@return boolean|nil exists nil when the lookup failed (timeout, LSP error, request not sent)
local function lookup_candidate_sync(jdtls_client, bufnr, candidate, simple_name)
    local answer, failure =
        jdtls_client:request_sync("workspace/symbol", { query = candidate.fqn }, SYMBOL_LOOKUP_TIMEOUT_MS, bufnr)
    if not answer then
        return record_symbol_answer(candidate, simple_name, failure or "request not sent")
    end

    return record_symbol_answer(candidate, simple_name, answer.err, answer.result)
end

--- Build the async warm for the wildcard candidates of one type.
--- The warm probes all the candidates in parallel and calls `done` after the last answer, so the
--- driver needs one replay for each unresolved type, not one for each candidate.
---@param jdtls_client vim.lsp.Client
---@param bufnr integer
---@param candidates { fqn: string, package: string }[] candidates without a cache entry (at least one)
---@param simple_name string
---@param failed table<string, boolean> failed_lookups of the request: gets the candidates whose lookup failed
---@return fun(done: fun())
local function build_wildcard_warm(jdtls_client, bufnr, candidates, simple_name, failed)
    return function(done)
        local pending = #candidates

        for _, candidate in ipairs(candidates) do
            local answered = false

            --- Settle this candidate one time, and the warm after the last candidate.
            ---@param err any
            ---@param symbols any
            local function on_answer(err, symbols)
                if answered then
                    return
                end
                answered = true

                if record_symbol_answer(candidate, simple_name, err, symbols) == nil then
                    failed[candidate.fqn] = true
                end

                pending = pending - 1
                if pending == 0 then
                    done()
                end
            end

            local sent = jdtls_client:request("workspace/symbol", { query = candidate.fqn }, on_answer, bufnr)

            -- `request` returns false when the message could not be sent (client detached /
            -- shutting down). Its handler never fires in that case, so settle the candidate
            -- here — otherwise the driver waits out the watchdog.
            if not sent then
                on_answer("request not sent")
            end
        end
    end
end

--- Resolve a type name, as written in the source, to its FQN using the imports and jdtls.
---@param type_name string
---@param direct_imports table<string, string>
---@param wildcard_imports string[]
---@param bufnr integer
---@return string|nil fqn nil when the type cannot be resolved
---@return boolean|nil unverified true when the FQN is the same-package guess after a FAILED wildcard
--- lookup: jdtls did not answer for a candidate, so the caller must not cache the result
local function resolve_type_fqn(type_name, direct_imports, wildcard_imports, bufnr)
    -- Extract and preserve generics and array brackets
    local generics = type_name:match("<.*>") or ""
    local array_brackets = type_name:match("[%[%]]+$") or ""
    local base_type = type_name:gsub("<.*>", ""):gsub("[%[%]]+$", "")

    -- Handle primitives, and arrays of them (e.g. byte[])
    if PRIMITIVE_TYPES[base_type] then
        return type_name
    end

    local parts = {}
    for part in base_type:gmatch("[^%.]+") do
        table.insert(parts, part)
    end

    -- Check for inner class notation: OuterClass.InnerClass (or deeper nesting)
    -- If ALL parts start with uppercase, this is a simple inner class reference
    -- (e.g., ProductDetailsResponseDto.StatusEnum, or a Lombok builder Person.PersonBuilder),
    -- NOT an FQN (e.g., com.example.SomeClass).
    -- Resolve the outer class through imports to build the full FQN.
    if #parts >= 2 then
        local all_class_like = true
        for _, part in ipairs(parts) do
            if not part:match("^[A-Z]") then
                all_class_like = false
                break
            end
        end

        if all_class_like then
            local outer_fqn, outer_unverified = resolve_type_fqn(parts[1], direct_imports, wildcard_imports, bufnr)
            if outer_fqn then
                local inner_suffix = table.concat(parts, ".", 2)
                local full_fqn = outer_fqn .. "." .. inner_suffix
                log.debug("Resolved inner class type:", base_type, "->", full_fqn)
                return full_fqn .. generics .. array_brackets, outer_unverified
            end
        end
    end

    -- Check if already FQN (contains dots and has lowercase package parts)
    if base_type:match("%.") then
        return type_name
    end

    -- Direct imports are authoritative per-file; they must win over any global cache.
    -- Previously this lived after a simple-name-keyed cache check, which caused
    -- cross-file pollution (e.g. a different file's same-package fallback getting
    -- returned for a file that has a direct import of the same simple name).
    if direct_imports[base_type] then
        log.debug("Found in direct imports:", base_type, "->", direct_imports[base_type])
        return direct_imports[base_type] .. generics .. array_brackets
    end

    -- Check java.lang types (implicit import)
    if JAVA_LANG_TYPES[base_type] then
        log.debug("Found in java.lang mapping:", base_type, "->", JAVA_LANG_TYPES[base_type])
        return JAVA_LANG_TYPES[base_type] .. generics .. array_brackets
    end

    -- A bare reference to a type nested inside the mapper's own class (e.g. a @Builder
    -- record used unqualified as a method parameter) has no import to match. Resolve it
    -- against its actual enclosing-type chain -- however deep -- before trying wildcard
    -- imports or the same-package fallback. This also needs no jdtls, so it works even
    -- while jdtls is still warming.
    local nested_type_names = get_nested_type_names(bufnr)
    local enclosing_chain = nested_type_names[base_type]
    if enclosing_chain then
        local package_name = get_mapper_class_info(bufnr)
        if package_name then
            local nested_fqn = package_name .. "." .. enclosing_chain .. "." .. base_type
            log.debug("Resolved type nested in enclosing chain:", base_type, "->", nested_fqn)
            return nested_fqn .. generics .. array_brackets
        end
    end

    -- Try wildcard imports via the jdtls of this buffer
    local jdtls_client = require("reef.lsp").get_client_by_name("jdtls", { bufnr = bufnr })

    if not jdtls_client then
        log.warn("jdtls client not available for type resolution - cannot resolve wildcard imports safely")
        -- Do NOT fall back to same-package assumption when JDTLS is not ready
        -- This prevents incorrect FQN resolution (e.g., com.example.mapper.DTO instead of com.example.dto.DTO)
        -- The caller reports the failure.
        return nil
    end

    -- The first candidate that jdtls knows wins. `lookup_failed` records a candidate that jdtls
    -- did not answer for; `missing` collects the candidates to warm in non-blocking mode.
    local lookup_failed = false
    local missing = {}
    for _, package in ipairs(wildcard_imports) do
        local candidate = { fqn = package .. "." .. base_type, package = package }
        local exists = nil

        -- Cache is keyed by candidate FQN (globally unambiguous), so hits are
        -- safe to share across buffers with different imports.
        local cached = verified_fqn_cache[candidate.fqn]
        if cached then
            cached.last_used = os.time()
            -- Legacy entries have no `exists` field and are treated as present.
            exists = cached.exists ~= false
            log.debug("Verified FQN cache hit:", candidate.fqn, "exists:", exists)
        elseif failed_lookups and failed_lookups[candidate.fqn] then
            -- The lookup failed earlier in this async request: do not ask again.
            lookup_failed = true
        elseif resolve_cache_only then
            -- Non-blocking mode: one warm probes all the missing candidates (below).
            table.insert(missing, candidate)
        else
            log.debug("Trying wildcard import:", candidate.fqn)
            exists = lookup_candidate_sync(jdtls_client, bufnr, candidate, base_type)
            lookup_failed = lookup_failed or exists == nil
        end

        if exists then
            return candidate.fqn .. generics .. array_brackets
        end
    end

    if #missing > 0 then
        error({
            __mapstruct_warm = build_wildcard_warm(jdtls_client, bufnr, missing, base_type, failed_lookups or {}),
        })
    end

    -- Same-package fallback: a guess that nothing verifies. After a failed lookup the type can
    -- also be in a wildcard package, so the second result tells the caller not to cache it.
    local package_name, _ = get_mapper_class_info(bufnr)
    if package_name then
        local same_package_fqn = package_name .. "." .. base_type
        log.debug("Assuming same package:", same_package_fqn)
        return same_package_fqn .. generics .. array_brackets, lookup_failed
    end

    log.warn("Could not resolve type:", base_type)
    return nil
end

--- Resolve the parameters and the return type of a mapper method.
--- The signature and the @MappingTarget flags come from Treesitter, the FQNs from the imports
--- and jdtls (resolve_type_fqn). The result is cached in method_params_cache.
---@param bufnr integer
---@param method_name string
---@param method_node TSNode|nil
---@param param_has_mapping_target table<string, boolean>|nil param_name -> true (@MappingTarget)
---@return { parameters: { name: string, type: string, is_mapping_target: boolean }[], return_type: string }|nil
local function get_all_method_parameters(bufnr, method_name, method_node, param_has_mapping_target)
    param_has_mapping_target = param_has_mapping_target or {}

    if not method_node then
        log.debug("get_all_method_parameters: method_node is nil")
        return nil
    end

    -- The cache key needs the signature and the imports: the resolved types depend on both
    local return_type_from_ts, params_from_ts = extract_method_signature_from_treesitter(method_node, bufnr)
    local direct_imports, wildcard_imports, imports_fingerprint = get_imports_from_source(bufnr)
    local cache_key =
        generate_method_cache_key(bufnr, imports_fingerprint, method_name, return_type_from_ts, params_from_ts)

    -- Check cache first
    local cached_entry = method_params_cache[cache_key]
    if cached_entry then
        log.info("Cache hit for method:", method_name)
        cached_entry.last_used = os.time()

        -- Update @MappingTarget flags
        for _, param in ipairs(cached_entry.value.parameters) do
            param.is_mapping_target = param_has_mapping_target[param.name] or false
        end

        return cached_entry.value
    end

    log.info("Cache miss for method:", method_name)

    -- Resolve return type
    local return_type_fqn, unverified = resolve_type_fqn(return_type_from_ts, direct_imports, wildcard_imports, bufnr)
    if not return_type_fqn then
        log.warn("Failed to resolve return type:", return_type_from_ts)
        return nil
    end

    -- Build parameters array with resolved FQNs
    local parameters = {}
    for i, param_info in ipairs(params_from_ts) do
        local param_type_fqn, param_unverified =
            resolve_type_fqn(param_info.type, direct_imports, wildcard_imports, bufnr)
        if not param_type_fqn then
            log.warn("Failed to resolve parameter type:", param_info.type)
            return nil
        end
        unverified = unverified or param_unverified

        table.insert(parameters, {
            name = param_info.name,
            type = param_type_fqn,
            is_mapping_target = param_has_mapping_target[param_info.name] or false,
        })

        log.info(
            string.format(
                "Parameter %d: name=%s, type=%s, @MappingTarget=%s",
                i,
                param_info.name,
                param_type_fqn,
                tostring(param_has_mapping_target[param_info.name] or false)
            )
        )
    end

    local result = {
        parameters = parameters,
        return_type = return_type_fqn,
    }

    -- Store in cache, but never a result with a same-package guess that a failed jdtls lookup
    -- left unverified: the next request must ask jdtls again.
    if unverified then
        log.warn("Method types not cached, a jdtls lookup failed for method:", method_name)
    else
        method_params_cache[cache_key] = {
            value = result,
            last_used = os.time(),
        }
        log.info("Cached result for method:", method_name)
    end

    return result
end

--- Convert an FQN to Java's inner class notation (`$` instead of `.` for inner classes).
--- For example: com.example.TestClasses.Person -> com.example.TestClasses$Person
--- (also a Lombok builder: com.example.Person.PersonBuilder -> com.example.Person$PersonBuilder).
--- This is needed because Java's Class.forName() requires $ for inner classes.
---
--- Strategy: the first segment that starts with uppercase is the outer class, and every
--- segment after it is an inner class.
---@param fqn string|nil
---@return string|nil
local function convert_to_java_inner_class_notation(fqn)
    if not fqn or fqn == "" then
        return fqn
    end

    local parts = {}
    for part in fqn:gmatch("[^%.]+") do
        table.insert(parts, part)
    end

    -- Find the first part that starts with uppercase (likely the outer class)
    local first_class_idx = nil
    for i, part in ipairs(parts) do
        if part:match("^[A-Z]") then
            first_class_idx = i
            break
        end
    end

    -- If we found a class and there are more parts after it (inner classes)
    if first_class_idx and first_class_idx < #parts then
        -- Join package parts with dots, then outer class, then inner classes with $
        local package_part = table.concat(parts, ".", 1, first_class_idx - 1)
        local class_parts = {}
        for i = first_class_idx, #parts do
            table.insert(class_parts, parts[i])
        end
        local class_part = table.concat(class_parts, "$")

        if package_part ~= "" then
            return package_part .. "." .. class_part
        else
            return class_part
        end
    end

    -- No inner class detected, return as-is
    return fqn
end

--- Drive a sync resolver without blocking the main loop (the engine of the `*_async` functions).
---
--- The wildcard-import FQN verification of the sync resolver blocks the main loop
--- (request_sync). Doing that from blink's completion hot path advances blink's
--- context id mid-request and strands the loading menu. Instead of threading
--- callbacks through the entire resolver (deep CPS rewrite), we drive the
--- existing sync code in a "collect-warm-replay" loop:
---
---   1. Set `resolve_cache_only` and pcall the resolver. The primitive that would
---      block on a cache miss raises `error({ __mapstruct_warm = fn })`.
---   2. Catch that, run the async warm `fn`, then re-attempt. The warm gives each of
---      its candidates an entry in verified_fqn_cache, or in the failed_lookups of this
---      request when the lookup failed, which guarantees progress.
---   3. Repeat until the sync pass completes against fully-warmed caches, or we hit
---      the iteration cap (defensive: the entries should always converge).
---
--- The callback gets a result table of the same shape as the resolver returns, exactly one time.
---@param resolve fun(): table
---@param callback fun(result: table)
---@param opts? { is_cancelled?: fun(): boolean } `is_cancelled` is asked before each replay; when it
--- returns true the driver stops with `{ ok = false, reason = "cancelled", message = "Cancelled" }`
local function resolve_context_async(resolve, callback, opts)
    local is_cancelled = opts and opts.is_cancelled
    -- The failed_lookups of this request: wildcard candidates whose lookup failed.
    local failed = {}
    local iterations = 0
    -- Each attempt warms one unresolved type (all its wildcard candidates in parallel), so a
    -- cold-cache mapper needs one attempt for each type without a direct import. Convergence
    -- is guaranteed anyway — a warm gives each of its candidates a cache entry or a
    -- failed_lookups entry that the replay will hit — so this cap is only a backstop against
    -- a logic bug.
    local MAX_ITERATIONS = 48

    --- Ask the caller whether it cancelled the request (false without `opts.is_cancelled`).
    ---@return boolean
    local function cancelled()
        if not is_cancelled then
            return false
        end

        local ok, answer = pcall(is_cancelled)
        if not ok then
            log.error("MapStruct async context: is_cancelled raised an error:", answer)
            return false
        end
        return answer == true
    end

    --- Run one pass of the resolver: answer, or warm the cache miss and replay.
    local function attempt()
        -- Before a replay: the warm took time, and the caller can have cancelled the request.
        if iterations > 0 and cancelled() then
            callback({ ok = false, reason = "cancelled", message = "Cancelled" })
            return
        end

        iterations = iterations + 1

        -- Save and restore the mode, do not reset it: a pass can run nested in another pass (or
        -- in a sync call) that waits in a blocking jdtls round-trip, and must not change its mode.
        local previous_cache_only, previous_failed = resolve_cache_only, failed_lookups
        resolve_cache_only, failed_lookups = true, failed
        local ok, result = pcall(resolve)
        resolve_cache_only, failed_lookups = previous_cache_only, previous_failed

        if ok then
            callback(result)
            return
        end

        -- A blocking primitive requested an async warm; run it, then replay.
        if type(result) == "table" and result.__mapstruct_warm then
            if iterations > MAX_ITERATIONS then
                log.error("MapStruct async context did not converge after", MAX_ITERATIONS, "warm iterations")
                callback({
                    ok = false,
                    reason = "invalid_context",
                    message = "Type resolution did not converge",
                })
                return
            end

            -- Exactly one of {warm settled via done(), warm raised, watchdog timeout}
            -- must advance the driver. Without this guard a warm that never calls its
            -- `done` callback leaves blink's async completion task unresolved and the
            -- menu strands on "Loading..." forever (there is no upstream timeout for
            -- async sources). `settled` collapses all three into a single transition.
            local settled = false
            local watchdog = nil

            --- Claim the single transition of this warm, and stop its watchdog timer.
            ---@return boolean claimed false when the warm is settled already
            local function settle()
                if settled then
                    return false
                end
                settled = true

                if watchdog and not watchdog:is_closing() then
                    watchdog:stop()
                    watchdog:close()
                end
                return true
            end

            --- The `done` callback of the warm: replay the resolver.
            local function resume()
                if settle() then
                    vim.schedule(attempt)
                end
            end

            --- End the request with an error: the warm raised, or the watchdog expired.
            ---@param message string
            local function fail(message)
                if settle() then
                    log.error("MapStruct async warm did not settle:", message)
                    callback({ ok = false, reason = "invalid_context", message = message })
                end
            end

            -- Watchdog: a warm that neither calls done() nor raises within the bound
            -- fails gracefully so the loading menu can always resolve.
            watchdog = vim.defer_fn(function()
                fail("Type resolution timed out")
            end, WARM_TIMEOUT_MS)

            local warm_ok, warm_err = pcall(result.__mapstruct_warm, resume)
            if not warm_ok then
                fail("Type resolution failed: " .. tostring(warm_err))
            end
            return
        end

        -- Genuine Lua error inside the resolver.
        log.error("MapStruct context resolution error:", result)
        callback({ ok = false, reason = "invalid_context", message = tostring(result) })
    end

    attempt()
end

--- Async, non-blocking variant of M.get_completion_context (see resolve_context_async).
---@param bufnr integer
---@param row integer zero-based row
---@param col integer zero-based column
---@param callback fun(result: table) called exactly one time, with the result of M.get_completion_context
---@param opts? { is_cancelled?: fun(): boolean } when `is_cancelled` returns true before a replay, the
--- result is `{ ok = false, reason = "cancelled", message = "Cancelled" }`
function M.get_completion_context_async(bufnr, row, col, callback, opts)
    resolve_context_async(function()
        return M.get_completion_context(bufnr, row, col)
    end, callback, opts)
end

--- Extract the completion context at a cursor position using Treesitter.
--- Optimized with early exit checks to avoid expensive operations for invalid contexts.
--- Returns: { ok = true, value = context } on success
---          { ok = false, reason = "error_code", message = "user message" } on failure
--- Error codes:
---   - "not_java_file": Not a Java file
---   - "not_in_string": Cursor not in string literal
---   - "not_in_mapping": Not in @Mapping/@ValueMapping annotation
---   - "jdtls_not_ready": JDTLS is still initializing
---   - "invalid_path": Could not extract path expression
---   - "invalid_context": Other context validation failed
---@param bufnr integer|nil buffer, default: the current buffer
---@param row integer zero-based row
---@param col integer zero-based column
---@return table
function M.get_completion_context(bufnr, row, col)
    -- Lazy initialization: Start cleanup timer on first use
    start_cleanup_timer()

    bufnr = bufnr or vim.api.nvim_get_current_buf()

    -- EARLY EXIT 1: Check filetype (fastest check)
    local filetype = vim.bo[bufnr].filetype
    if filetype ~= "java" then
        log.debug("Not a Java file:", filetype)
        return { ok = false, reason = "not_java_file", message = "Not a Java file" }
    end

    -- EARLY EXIT 2: Get treesitter node at cursor
    local node = get_node_at_cursor(bufnr, row, col)
    if not node then
        log.debug("No node at cursor")
        return { ok = false, reason = "invalid_context", message = "No treesitter node at cursor" }
    end

    log.debug("Node type at cursor:", node:type())

    -- EARLY EXIT 3: Check if we're in a string literal (fast treesitter check)
    local string_node = node
    if node:type() ~= "string_literal" then
        string_node = find_parent_node(node, "string_literal")
    end

    if not string_node then
        log.debug("Not in string literal")
        return { ok = false, reason = "not_in_string", message = "Not in a string literal" }
    end

    -- The column of the opening quote is before the text of the string (the node starts there,
    -- so Treesitter finds it), and there is no path before the cursor.
    local string_row, string_col = string_node:start()
    if row == string_row and col <= string_col then
        log.debug("On the opening quote of the string literal")
        return { ok = false, reason = "not_in_string", message = "Not in a string literal" }
    end

    -- EARLY EXIT 4: Check if string is inside @Mapping annotation (medium cost)
    -- Try source attribute first (most common)
    local value_node, annotation_node, is_value_mapping = find_annotation_element(string_node, "source", bufnr)
    local attribute_type = "source"

    if not value_node then
        -- Try target attribute
        value_node, annotation_node, is_value_mapping = find_annotation_element(string_node, "target", bufnr)
        attribute_type = "target"
    end

    if not value_node or not annotation_node then
        log.debug("Not in @Mapping/@ValueMapping source/target")
        return { ok = false, reason = "not_in_mapping", message = "Not in a MapStruct @Mapping annotation" }
    end

    -- At this point, we've confirmed we're in a valid MapStruct annotation context
    -- Now we can proceed with expensive operations (type resolution with jdtls)

    local mapping_type = is_value_mapping and "ValueMapping" or "Mapping"
    log.info("Detected annotation: @" .. mapping_type .. ", attribute:", attribute_type)

    -- EARLY EXIT 6: Check if JDTLS is ready before attempting any type resolution
    -- This prevents incorrect FQN resolution when JDTLS is still initializing or compiling
    if not is_jdtls_ready(bufnr) then
        log.warn("JDTLS is not ready yet - cannot resolve types safely")
        return {
            ok = false,
            reason = "jdtls_not_ready",
            message = "JDTLS is still initializing or compiling. Please wait and try again.",
        }
    end

    -- EARLY EXIT 7: Extract and validate path expression (before the type resolution)
    local path_expr = extract_path_from_string(string_node, bufnr, col)
    if path_expr == nil then
        log.debug("Could not extract path")
        return { ok = false, reason = "invalid_path", message = "Could not extract path expression" }
    end

    -- For ValueMapping, only empty path is valid (enum constants, no nested paths)
    if is_value_mapping and path_expr ~= "" then
        log.debug("ValueMapping does not support nested paths")
        return { ok = false, reason = "invalid_path", message = "ValueMapping does not support nested paths" }
    end

    log.debug("Path expression: '" .. path_expr .. "'")

    -- Find the method declaration
    local method_node = find_method_declaration(annotation_node)
    if not method_node then
        log.debug("No method declaration found")
        return { ok = false, reason = "invalid_context", message = "No method declaration found" }
    end

    -- Get method name for parameter extraction
    local method_name_node = method_node:field("name")[1]
    if not method_name_node then
        log.debug("Could not get method name")
        return { ok = false, reason = "invalid_context", message = "Could not get method name" }
    end
    local method_name = get_node_text(method_name_node, bufnr)

    if attribute_type == "source" then
        -- For source attribute, get ALL method parameters (excluding @MappingTarget)
        -- Use Treesitter to detect @MappingTarget
        local mapping_target_params = get_mapping_target_params(method_node, bufnr)

        local result = get_all_method_parameters(bufnr, method_name, method_node, mapping_target_params)

        if not result or not result.parameters or #result.parameters == 0 then
            log.debug("Could not extract method parameters")
            return { ok = false, reason = "invalid_context", message = "Could not extract method parameters" }
        end

        -- Filter out @MappingTarget parameters (they are targets, not sources)
        local sources = {}
        for _, param in ipairs(result.parameters) do
            log.debug(
                string.format(
                    "Checking parameter: name=%s, type=%s, is_mapping_target=%s",
                    param.name,
                    param.type,
                    tostring(param.is_mapping_target)
                )
            )
            if not param.is_mapping_target then
                table.insert(sources, {
                    name = param.name,
                    type = convert_to_java_inner_class_notation(param.type),
                })
                log.info("Added source parameter:", param.name, param.type)
            else
                log.info("Skipped @MappingTarget parameter:", param.name)
            end
        end

        if #sources == 0 then
            log.warn("No source parameters found (all are @MappingTarget?)")
            return {
                ok = false,
                reason = "invalid_context",
                message = "No source parameters found (all are @MappingTarget?)",
            }
        end

        log.info(string.format("Built sources array with %d parameter(s)", #sources))

        return {
            ok = true,
            value = {
                sources = sources, -- Array of {name, type}
                path_expression = path_expr,
                attribute_type = attribute_type, -- "source"
                is_enum = is_value_mapping, -- true for @ValueMapping (enum constants)
                line = row,
                col = col,
            },
        }
    elseif attribute_type == "target" then
        -- For target attribute, we need to determine the target type:
        -- 1. If method has @MappingTarget parameter, use that parameter's type
        -- 2. Otherwise, use the return type (resolved in the same call)

        -- Use Treesitter to detect @MappingTarget
        local mapping_target_params = get_mapping_target_params(method_node, bufnr)
        local result = get_all_method_parameters(bufnr, method_name, method_node, mapping_target_params)
        local target_type = nil

        if result and result.parameters and #result.parameters > 0 then
            -- Look for @MappingTarget parameter
            for _, param in ipairs(result.parameters) do
                if param.is_mapping_target then
                    target_type = param.type
                    log.info("Found @MappingTarget parameter, using type:", target_type)
                    break
                end
            end
        end

        -- If no @MappingTarget found, use the return type from the same call
        if not target_type then
            if result and result.return_type then
                target_type = result.return_type
                log.info("Using return type:", target_type)
            else
                log.debug("Could not resolve target class")
                return { ok = false, reason = "invalid_context", message = "Could not resolve target class" }
            end
        end

        -- Check if target type is void (invalid)
        if target_type == "void" then
            log.error("Target type is void, cannot navigate fields")
            return {
                ok = false,
                reason = "invalid_context",
                message = "Method has void return type and no @MappingTarget parameter",
            }
        end

        return {
            ok = true,
            value = {
                class_name = convert_to_java_inner_class_notation(target_type), -- Convert to $ notation for Java
                path_expression = path_expr,
                attribute_type = attribute_type, -- "target"
                is_enum = is_value_mapping, -- true for @ValueMapping (enum constants)
                line = row,
                col = col,
            },
        }
    else
        log.error("Unknown attribute type:", attribute_type)
        return { ok = false, reason = "invalid_context", message = "Unknown attribute type: " .. attribute_type }
    end
end

--- Resolve the source and target root types for the mapper method at a position.
---@param bufnr integer
---@param row integer zero-based row
---@param col integer zero-based column
---@return table result `{ ok = true, value = { sources, target_type, method_name } }` on success
function M.get_method_type_context(bufnr, row, col)
    start_cleanup_timer()

    bufnr = bufnr or vim.api.nvim_get_current_buf()
    if vim.bo[bufnr].filetype ~= "java" then
        return { ok = false, reason = "not_java_file", message = "Not a Java file" }
    end

    if not is_jdtls_ready(bufnr) then
        return {
            ok = false,
            reason = "jdtls_not_ready",
            message = "JDTLS is still initializing or compiling. Please wait and try again.",
        }
    end

    local node = get_node_at_cursor(bufnr, row, col)
    local method_node = find_parent_node(node, "method_declaration")
    if not method_node then
        return { ok = false, reason = "invalid_context", message = "No method declaration found" }
    end

    local method_name_node = method_node:field("name")[1]
    if not method_name_node then
        return { ok = false, reason = "invalid_context", message = "Could not get method name" }
    end

    local method_name = get_node_text(method_name_node, bufnr)
    local mapping_target_params = get_mapping_target_params(method_node, bufnr)
    local method_types = get_all_method_parameters(bufnr, method_name, method_node, mapping_target_params)
    if not method_types then
        return { ok = false, reason = "invalid_context", message = "Could not resolve mapper method types" }
    end

    local sources = {}
    local target_type = nil
    for _, parameter in ipairs(method_types.parameters or {}) do
        if parameter.is_mapping_target then
            target_type = parameter.type
        else
            sources[#sources + 1] = {
                name = parameter.name,
                type = convert_to_java_inner_class_notation(parameter.type),
            }
        end
    end

    target_type = target_type or method_types.return_type
    if #sources == 0 then
        return { ok = false, reason = "invalid_context", message = "Mapper method has no source parameters" }
    end
    if not target_type or target_type == "void" then
        return { ok = false, reason = "invalid_context", message = "Could not resolve mapper target type" }
    end

    return {
        ok = true,
        value = {
            method_name = method_name,
            sources = sources,
            target_type = convert_to_java_inner_class_notation(target_type),
        },
    }
end

--- Asynchronously resolve mapper method source and target root types (see resolve_context_async).
---@param bufnr integer
---@param row integer zero-based row
---@param col integer zero-based column
---@param callback fun(result: table) called exactly one time, with the result of M.get_method_type_context
---@param opts? { is_cancelled?: fun(): boolean } when `is_cancelled` returns true before a replay, the
--- result is `{ ok = false, reason = "cancelled", message = "Cancelled" }`
function M.get_method_type_context_async(bufnr, row, col, callback, opts)
    resolve_context_async(function()
        return M.get_method_type_context(bufnr, row, col)
    end, callback, opts)
end

return M
