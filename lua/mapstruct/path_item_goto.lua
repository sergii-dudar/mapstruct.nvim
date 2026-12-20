local util = require("reef.util")
local mapstruct = require("mapstruct")
local jdtls_util = require("reef.java.jdtls")
local lsp_util = require("reef.lsp")

local M = {}

-- A member that is not declared in the class of the path is searched in the supertypes of that
-- class (see `find_member_in_hierarchy`). Limits of that search: the depth of the supertype
-- chain, the number of jdtls `textDocument/definition` requests for one goto, and the time
-- that one such request can take (a request without an answer must not leave the goto
-- without a jump and without a message).
local MAX_SUPERTYPE_DEPTH = 5
local MAX_SUPERTYPE_LOOKUPS = 10
local SUPERTYPE_LOOKUP_TIMEOUT_MS = 3000

-- tree-sitter-java node types of a type declaration. Each can contain nested type declarations.
local TYPE_DECLARATION_NODES = {
    class_declaration = true,
    interface_declaration = true,
    enum_declaration = true,
    record_declaration = true,
    annotation_type_declaration = true,
}

-- Member matchers (each returns the 0-indexed column of the member on `line`, or nil).
-- Kept separate so `find_field_position` can order them by the mapping side we came from
-- (a `source` reads via a getter, a `target` writes via a setter), which is what makes
-- the landing consistent — generated types (e.g. Avro) name fields in snake_case
-- (`segment_id`) but accessors in camelCase (`getSegmentId`), so matching the camelCase
-- member against a field declaration is unreliable while the accessor is exact.

--- A field / record-component DECLARATION: a token that can end a type (a word character,
--- `>` or `]` for generics / arrays), then the name, then a terminator (`;` `=` `,` `)`).
--- The token before the name rejects an assignment (`this.name = name;`) and a call
--- argument (`foo(a, name)`). It does NOT reject every plain mention: `return name;` matches
--- too, because `return` ends in a word character. The scan keeps the first hit in the
--- class, and a field is normally declared before the methods that mention it.
--- With `allow_eol` the end of the line is a terminator too: the last component of a record
--- header that is written on several lines has no `,` or `)` after it on its line.
---@param line string
---@param esc string vim.pesc'd member name
---@param allow_eol? boolean accept the end of the line as a terminator (record header)
---@return integer|nil col 0-indexed
local function find_field_decl(line, esc, allow_eol)
    local c = line:find('[^"][%w_>%]]%s+' .. esc .. "%f[^%w_]%s*[;=,)]")
    if not c and allow_eol then
        c = line:find('[^"][%w_>%]]%s+' .. esc .. "%s*$")
    end
    if c then
        local name_start = line:find(esc .. "%f[^%w_]", c)
        return name_start and name_start - 1 or c - 1
    end
    return nil
end

--- JavaBeans getter `getName(`, or `isName(` for a boolean property (name capitalized).
--- Exact regardless of field casing. The left word boundary keeps a longer method name that
--- ends in the same text (`targetName(`) from matching.
---@param line string
---@param ecap string vim.pesc'd capitalized name
---@return integer|nil col 0-indexed
local function find_getter(line, ecap)
    local c = line:find("%f[%w_]get" .. ecap .. "%s*%(") or line:find("%f[%w_]is" .. ecap .. "%s*%(")
    return c and c - 1 or nil
end

--- JavaBeans setter `setName(` (name capitalized). The left word boundary keeps a longer
--- method name that ends in the same text (`resetName(`) from matching.
---@param line string
---@param ecap string vim.pesc'd capitalized name
---@return integer|nil col 0-indexed
local function find_setter(line, ecap)
    local c = line:find("%f[%w_]set" .. ecap .. "%s*%(")
    return c and c - 1 or nil
end

--- Record accessor / fluent getter: `name()` with no arguments.
---@param line string
---@param esc string vim.pesc'd member name
---@return integer|nil col 0-indexed
local function find_accessor(line, esc)
    local c = line:find("%f[%w_]" .. esc .. "%f[^%w_]%s*%(%s*%)")
    return c and c - 1 or nil
end

--- Fluent builder setter: `name(<arg>…)` (arguments present) — distinct from the
--- no-arg accessor above.
---@param line string
---@param esc string vim.pesc'd member name
---@return integer|nil col 0-indexed
local function find_fluent(line, esc)
    local c = line:find("%f[%w_]" .. esc .. "%f[^%w_]%s*%(%s*[%w_@]")
    return c and c - 1 or nil
end

--- Enum constant: a word-bounded name that is NOT part of a qualified name (`Foo.NEW`).
--- Enum declarations end in a delimiter (`,` `;` `(` `{`), whitespace/comment, OR end of
--- line — the last constant has no trailing comma (`… DELIVERED,` then `CANCELLED` then
--- `}`), so we accept any following char except `.` rather than requiring a delimiter.
--- Only used when the attribute type is an actual enum, so matching a bare UPPER_CASE
--- token is safe (enum bodies declare constants before members).
---@param line string
---@param esc string vim.pesc'd member name
---@return integer|nil col 0-indexed
local function find_enum_const(line, esc)
    local init = 1
    while true do
        local s, e = line:find("%f[%w_]" .. esc .. "%f[^%w_]", init)
        if not s then
            return nil
        end
        -- Skip qualified-name occurrences (`Status.CANCELLED.name()`); a constant
        -- declaration is never immediately followed by a dot.
        if line:sub(e + 1, e + 1) ~= "." then
            return s - 1
        end
        init = e + 1
    end
end

--- Count the `{` and `}` of a line of Java code. String literals, character literals and a
--- `//` comment are ignored, so that a brace in a text (`"}"`) does not change the depth.
---@param code string
---@return integer opens
---@return integer closes
local function count_braces(code)
    local stripped = code:gsub("\\.", ""):gsub('"[^"]*"', ""):gsub("'[^']*'", ""):gsub("//.*$", "")
    local _, opens = stripped:gsub("{", "")
    local _, closes = stripped:gsub("}", "")
    return opens, closes
end

--- Find the position of a field or method (getter/setter/builder) in a Java class.
--- Only the lines of the class are scanned: from its declaration line to the line that closes
--- its body, so that a later sibling type or the enclosing type cannot give a hit.
--- Matchers are tried by preference (see `pref`): the FIRST hit of each matcher is recorded
--- while scanning the class, then the highest-priority matcher that hit wins — so
--- physical order in the file never lets a lower-priority form (e.g. the field) beat a
--- higher-priority one (e.g. the getter) that appears later.
---@param bufnr integer|nil buffer number (0 or nil for the current buffer)
---@param class_name string simple name of the class (can be an inner class)
---@param field_name string the member name to search for
---@param pref? { attribute_type?: "source"|"target", is_enum?: boolean } mapping side hint
---@return integer|nil line 1-indexed, nil when the member is not found
---@return integer|nil col 0-indexed
local function find_field_position(bufnr, class_name, field_name, pref)
    bufnr = bufnr or 0
    pref = pref or {}
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

    local escaped_field_name = vim.pesc(field_name)
    local capitalized = field_name:sub(1, 1):upper() .. field_name:sub(2)
    local escaped_capitalized = vim.pesc(capitalized)

    -- Named matchers, bound to this member's escaped forms. Each gets the line and
    -- `in_record_header` (true on the lines of a record header, before the body opens).
    local field = {
        name = "field",
        fn = function(l, in_record_header)
            return find_field_decl(l, escaped_field_name, in_record_header)
        end,
    }
    local getter = {
        name = "getter",
        fn = function(l)
            return find_getter(l, escaped_capitalized)
        end,
    }
    local setter = {
        name = "setter",
        fn = function(l)
            return find_setter(l, escaped_capitalized)
        end,
    }
    local accessor = {
        name = "accessor",
        fn = function(l)
            return find_accessor(l, escaped_field_name)
        end,
    }
    local fluent = {
        name = "fluent",
        fn = function(l)
            return find_fluent(l, escaped_field_name)
        end,
    }
    local enum_const = {
        name = "enum",
        fn = function(l)
            return find_enum_const(l, escaped_field_name)
        end,
    }

    -- Preference order. Source reads → getter/accessor first; target writes →
    -- setter/fluent first; enum attributes → the constant. Field is a fallback.
    local order
    if pref.is_enum then
        order = { enum_const, getter, accessor, field }
    elseif pref.attribute_type == "source" then
        order = { getter, accessor, field, fluent, setter }
    elseif pref.attribute_type == "target" then
        order = { setter, fluent, field, accessor, getter }
    else
        order = { field, getter, accessor, setter, fluent }
    end

    -- Pre-compile class detection patterns
    -- Use word boundary to handle cases where class name is at end of line
    local escaped_class_name = vim.pesc(class_name)
    local record_pattern = "record%s+" .. escaped_class_name .. "%f[^%w_]"
    local class_patterns = {
        "class%s+" .. escaped_class_name .. "%f[^%w_]",
        "interface%s+" .. escaped_class_name .. "%f[^%w_]",
        record_pattern,
        "enum%s+" .. escaped_class_name .. "%f[^%w_]",
    }

    -- The target class starts at its declaration line and ends where its body closes.
    -- `body_depth` counts the open `{` after the class name; `body_opened` says that the `{`
    -- of the body was seen (it can be on a later line than the name).
    local in_target_class = false
    local in_record = false
    local body_opened = false
    local body_depth = 0
    local hits = {} -- matcher name -> { line_num, col }

    for line_num, line in ipairs(lines) do
        -- The part of the line whose braces belong to the class: on the declaration line
        -- only the text after the class name (an annotation before it can have its own `{}`).
        local class_code = line

        -- Check if we found the target class/record (optimized)
        if not in_target_class then
            for _, pattern in ipairs(class_patterns) do
                local _, name_end = line:find(pattern)
                if name_end then
                    in_target_class = true
                    in_record = pattern == record_pattern
                    body_opened = false
                    body_depth = 0
                    class_code = line:sub(name_end + 1)
                    break
                end
            end
        end

        -- While inside the target class, record the first hit of each matcher.
        if in_target_class then
            local in_record_header = in_record and not body_opened
            for _, matcher in ipairs(order) do
                if not hits[matcher.name] then
                    local col = matcher.fn(line, in_record_header)
                    if col then
                        hits[matcher.name] = { line_num, col }
                    end
                end
            end

            -- Leave the target class on the line that closes its body.
            local opens, closes = count_braces(class_code)
            body_opened = body_opened or opens > 0
            body_depth = body_depth + opens - closes
            if body_opened and body_depth <= 0 then
                in_target_class = false
            end
        end
    end

    -- Highest-priority matcher that hit wins.
    for _, matcher in ipairs(order) do
        local hit = hits[matcher.name]
        if hit then
            return hit[1], hit[2]
        end
    end

    return nil, nil
end

--- Add the current location to the jump list before a manual cursor move.
---@return boolean
local function push_current_position_to_jumplist()
    local ok, pushed = pcall(function()
        local bufnr = vim.api.nvim_get_current_buf()
        local line_count = vim.api.nvim_buf_line_count(bufnr)
        if line_count < 2 then
            return false
        end

        local view = vim.fn.winsaveview()
        local cursor = vim.api.nvim_win_get_cursor(0)
        if cursor[1] < line_count then
            vim.cmd("normal! G")
        else
            vim.cmd("normal! gg")
        end
        vim.fn.winrestview(view)

        return true
    end)

    return ok and pushed == true
end

--- Find a member in one class buffer. A Lombok builder (`PersonBuilder`) has no source of its
--- own, so when the member is not found for such a name the owner class (`Person`) is searched.
---@param bufnr integer
---@param simple_name string simple class name
---@param member_name string
---@param pref? { attribute_type?: "source"|"target", is_enum?: boolean } mapping side hint
---@return integer|nil line 1-indexed, nil when the member is not found
---@return integer|nil col 0-indexed
---@return string searched_name the class name of the last search (the owner of a builder)
local function find_member_in_class(bufnr, simple_name, member_name, pref)
    local line_num, col = find_field_position(bufnr, simple_name, member_name, pref)
    if not line_num and vim.endswith(simple_name, "Builder") and #simple_name > #"Builder" then
        simple_name = simple_name:sub(1, #simple_name - #"Builder")
        line_num, col = find_field_position(bufnr, simple_name, member_name, pref)
    end
    return line_num, col, simple_name
end

--- Find the declaration node of the type `class_name` (top-level or nested), in source order.
---@param node TSNode the `program` node or the body of a type
---@param bufnr integer
---@param class_name string simple type name
---@return TSNode|nil
local function find_type_declaration(node, bufnr, class_name)
    for child in node:iter_children() do
        local node_type = child:type()
        if TYPE_DECLARATION_NODES[node_type] then
            local name_node = child:field("name")[1]
            if name_node and vim.treesitter.get_node_text(name_node, bufnr) == class_name then
                return child
            end
            local body = child:field("body")[1]
            local nested = body and find_type_declaration(body, bufnr, class_name)
            if nested then
                return nested
            end
        elseif node_type == "enum_body_declarations" then
            -- The members of an enum are one level below its body.
            local nested = find_type_declaration(child, bufnr, class_name)
            if nested then
                return nested
            end
        end
    end
    return nil
end

--- The identifier that names a type in an `extends` clause: `Base`, `Base<T>` and
--- `pkg.Outer.Base` all give the node of `Base`.
---@param type_node TSNode|nil
---@return TSNode|nil
local function type_name_node(type_node)
    if not type_node then
        return nil
    end
    local node_type = type_node:type()
    if node_type == "type_identifier" then
        return type_node
    end
    if node_type == "generic_type" then
        return type_name_node(type_node:named_child(0))
    end
    if node_type == "scoped_type_identifier" then
        local last
        for child in type_node:iter_children() do
            if child:type() == "type_identifier" then
                last = child
            end
        end
        return last
    end
    return nil
end

--- Find where the supertypes of a type are named in its declaration: the superclass of a
--- class, or the extended interfaces of an interface in source order. The interfaces that a
--- class, record or enum implements are not included. Treesitter-based; an empty list when
--- the buffer has no Java parser or the type is not declared in it.
---@param bufnr integer
---@param class_name string simple type name
---@return { row: integer, col: integer, name: string }[] 0-indexed row and byte column of each supertype name
local function find_supertype_positions(bufnr, class_name)
    local positions = {}
    -- Treesitter can raise for a buffer that it cannot parse: no supertypes then.
    pcall(function()
        local parser = vim.treesitter.get_parser(bufnr, "java")
        local tree = parser and parser:parse()[1]
        local declaration = tree and find_type_declaration(tree:root(), bufnr, class_name)
        if not declaration then
            return
        end

        local type_nodes = {}
        if declaration:type() == "class_declaration" then
            local superclass = declaration:field("superclass")[1]
            type_nodes[1] = superclass and superclass:named_child(0)
        elseif declaration:type() == "interface_declaration" then
            for child in declaration:iter_children() do
                if child:type() == "extends_interfaces" then
                    local type_list = child:named_child(0)
                    for index = 0, (type_list and type_list:named_child_count() or 0) - 1 do
                        type_nodes[#type_nodes + 1] = type_list:named_child(index)
                    end
                end
            end
        end

        for _, type_node in ipairs(type_nodes) do
            local name_node = type_name_node(type_node)
            if name_node then
                local row, col = name_node:start()
                positions[#positions + 1] =
                    { row = row, col = col, name = vim.treesitter.get_node_text(name_node, bufnr) }
            end
        end
    end)
    return positions
end

--- URI of the first location of a `textDocument/definition` result (`Location`,
--- `Location[]` or `LocationLink[]`).
---@param result any
---@return string|nil
local function first_location_uri(result)
    if type(result) ~= "table" then
        return nil
    end
    local location = result[1] or result
    if type(location) ~= "table" then
        return nil
    end
    local uri = location.uri or location.targetUri
    return type(uri) == "string" and uri or nil
end

--- Ask jdtls where the type that is named at a position of a buffer is declared.
--- `callback` is called exactly one time: with the URI of the declaration, or with nil when
--- there is no answer (an empty result, a request that could not be sent, or the timeout).
---@param client vim.lsp.Client jdtls
---@param bufnr integer buffer that names the type
---@param position { row: integer, col: integer } 0-indexed row and byte column of the type name
---@param callback fun(uri: string|nil, timed_out: boolean)
local function request_type_definition(client, bufnr, position, callback)
    local settled = false

    --- Answer the caller one time; later answers (a late response, the timeout) are dropped.
    ---@param uri string|nil
    ---@param timed_out? boolean
    local function settle(uri, timed_out)
        if settled then
            return
        end
        settled = true
        callback(uri, timed_out == true)
    end

    local line = vim.api.nvim_buf_get_lines(bufnr, position.row, position.row + 1, false)[1] or ""
    local params = {
        textDocument = { uri = vim.uri.from_buf(bufnr) },
        position = {
            line = position.row,
            character = vim.str_utfindex(line, client.offset_encoding or "utf-16", position.col, false),
        },
    }
    local ok, sent = pcall(client.request, client, "textDocument/definition", params, function(_, result)
        vim.schedule(function()
            settle(first_location_uri(result))
        end)
    end)
    if not ok or not sent then
        settle(nil)
        return
    end
    vim.defer_fn(function()
        settle(nil, true)
    end, SUPERTYPE_LOOKUP_TIMEOUT_MS)
end

--- Where a member was found: the loaded buffer and URI of the declaring class, the 1-indexed
--- line and the 0-indexed column.
---@alias mapstruct.MemberHit { bufnr: integer, uri: string, line: integer, col: integer }

--- Find a member in a class and, when it is not declared there, in the supertypes of the
--- class: the superclass chain of a class, the extended interfaces of an interface (in
--- order, depth first). Each supertype is resolved with a jdtls `textDocument/definition`
--- request on its name in the `extends` clause, and its buffer is loaded for the search.
--- The search stops at `MAX_SUPERTYPE_DEPTH` levels, after `MAX_SUPERTYPE_LOOKUPS` requests,
--- or when jdtls does not answer a request in time. Without a jdtls client only the first
--- class is searched.
--- `callback` is called exactly one time, with the hit (or nil) and the class name that was
--- searched in the first class (the owner for a Lombok builder).
---@param start { bufnr: integer, uri: string, class_name: string } loaded buffer of the class of the path
---@param member_name string
---@param pref? { attribute_type?: "source"|"target", is_enum?: boolean } mapping side hint
---@param callback fun(hit: mapstruct.MemberHit|nil, searched_name: string)
local function find_member_in_hierarchy(start, member_name, pref, callback)
    local client = lsp_util.get_client_by_name("jdtls")
    local lookups = 0
    local visited = { [start.uri .. "#" .. start.class_name] = true }
    local first_searched_name = start.class_name

    --- Search one class, then its supertypes. `done` gets the hit, or nil.
    ---@param class { bufnr: integer, uri: string, class_name: string }
    ---@param depth integer 0 for the class of the path
    ---@param done fun(hit: mapstruct.MemberHit|nil)
    local function search(class, depth, done)
        local line_num, col, searched_name = find_member_in_class(class.bufnr, class.class_name, member_name, pref)
        if depth == 0 then
            first_searched_name = searched_name
        end
        if line_num then
            done({ bufnr = class.bufnr, uri = class.uri, line = line_num, col = col or 0 })
            return
        end
        if not client or depth >= MAX_SUPERTYPE_DEPTH then
            done(nil)
            return
        end

        local positions = find_supertype_positions(class.bufnr, class.class_name)
        if #positions == 0 and searched_name ~= class.class_name then
            -- A Lombok builder is not in the source: use the supertypes of its owner.
            positions = find_supertype_positions(class.bufnr, searched_name)
        end

        local index = 0
        --- Resolve and search the next supertype of this class; `done(nil)` after the last one.
        local function next_supertype()
            index = index + 1
            local position = positions[index]
            if not position or lookups >= MAX_SUPERTYPE_LOOKUPS then
                done(nil)
                return
            end

            lookups = lookups + 1
            request_type_definition(client, class.bufnr, position, function(uri, timed_out)
                if timed_out then
                    lookups = MAX_SUPERTYPE_LOOKUPS -- jdtls does not answer: make no more requests
                end
                local key = uri and (uri .. "#" .. position.name)
                if not key or visited[key] then
                    next_supertype()
                    return
                end
                visited[key] = true

                local super_bufnr = vim.uri.to_buf(uri)
                if not pcall(vim.fn.bufload, super_bufnr) then
                    next_supertype()
                    return
                end
                search({ bufnr = super_bufnr, uri = uri, class_name = position.name }, depth + 1, function(hit)
                    if hit then
                        done(hit)
                    else
                        next_supertype()
                    end
                end)
            end)
        end

        next_supertype()
    end

    search(start, 0, function(hit)
        callback(hit, first_searched_name)
    end)
end

local function get_mapping_path_under_cursor()
    local full = util.get_token_under_cursor('"')
    local member = util.get_token_under_cursor('[%."]')
    local member_with_right = util.get_token_under_cursor_sides('[%."]', '"')

    -- Early returns for invalid cases
    if not full or full == "" or not member or member == "" or (full and full:find("=")) then
        return {}
    end

    -- Simple case: member without path
    if full == member then
        return { member = member }
    end

    -- Extract the parent path, including the trailing dot expected by the path explorer.
    local path = full:sub(1, #full - #member_with_right)
    if path == "" then
        return { member = member }
    end

    return { path = path, member = member }
end

--- Return current-buffer cursor params in MapStruct's expected shape.
---@return { bufnr: integer, row: integer, col: integer }
local function get_current_cursor_params()
    local row, col = unpack(vim.api.nvim_win_get_cursor(0))
    return {
        bufnr = vim.api.nvim_get_current_buf(),
        row = row - 1,
        col = col,
    }
end

--- Copy cursor params and optionally force the parent path used for lookup.
---@param params table
---@param current_path table
---@return table
local function get_lookup_params(params, current_path)
    local lookup_params = vim.deepcopy(params)
    if current_path.path then
        lookup_params.path_expression = current_path.path
    end

    return lookup_params
end

--- Remove Java generic arguments from a type name.
---@param type_name string|nil
---@return string|nil
local function erase_type_arguments(type_name)
    if type(type_name) ~= "string" then
        return type_name
    end

    local result = {}
    local generic_depth = 0

    for idx = 1, #type_name do
        local char = type_name:sub(idx, idx)
        if char == "<" then
            generic_depth = generic_depth + 1
        elseif char == ">" then
            generic_depth = math.max(generic_depth - 1, 0)
        elseif generic_depth == 0 then
            table.insert(result, char)
        end
    end

    return table.concat(result):gsub("%s+", "")
end

-- JDK / primitive value types MapStruct maps `@ValueMapping` to/from that are NOT enums.
-- A @ValueMapping value against one of these is a plain literal (e.g. `target = "N/A"`),
-- so there is no enum constant / member to navigate to — unlike an enum-to-enum mapping.
-- Simple names, matched after erasing generics and array brackets.
local DEFAULT_NON_ENUM_TYPES = {
    String = true,
    CharSequence = true,
    Object = true,
    Number = true,
    Integer = true,
    Long = true,
    Short = true,
    Byte = true,
    Double = true,
    Float = true,
    Boolean = true,
    Character = true,
    BigDecimal = true,
    BigInteger = true,
    -- primitives
    ["int"] = true,
    ["long"] = true,
    ["short"] = true,
    ["byte"] = true,
    ["double"] = true,
    ["float"] = true,
    ["boolean"] = true,
    ["char"] = true,
}

--- Whether a type is a default (non-enum) value type — String / Integer / primitive / etc.
--- Used to skip the enum-constant goto for a @ValueMapping value whose type is not an enum.
---@param type_name string|nil
---@return boolean
local function is_default_non_enum_type(type_name)
    local erased = erase_type_arguments(type_name)
    if not erased or erased == "" then
        return false
    end
    erased = erased:gsub("%[%]$", "")
    local simple = erased:match("[^%.%$]+$") or erased
    return DEFAULT_NON_ENUM_TYPES[simple] == true
end

--- The type a @ValueMapping value refers to, for the attribute side under the cursor:
--- `target` → the target type; `source` → the (single) source parameter's type.
---@param ctx table|nil completion context value
---@return string|nil
local function value_mapping_type(ctx)
    if not ctx then
        return nil
    end
    if ctx.attribute_type == "target" then
        return ctx.class_name
    end
    if ctx.attribute_type == "source" and ctx.sources and ctx.sources[1] then
        return ctx.sources[1].type
    end
    return nil
end

--- Return source root when path is exactly a direct method-parameter object path.
---@param path string|nil
---@return string|nil
local function get_direct_source_root(path)
    if type(path) ~= "string" then
        return nil
    end

    return path:match("^([%w_]+)%.$")
end

--- Find a source parameter in a completion context by name.
---@param completion_ctx table
---@param source_name string
---@return table|nil
local function find_source_by_name(completion_ctx, source_name)
    for _, source in ipairs(completion_ctx.sources or {}) do
        if source.name == source_name then
            return source
        end
    end

    return nil
end

--- Return load FQN and simple class name for a Java source type.
---@param type_name string|nil
---@return string|nil class_fqn
---@return string|nil simple_name
local function get_class_parts(type_name)
    local class_fqn = erase_type_arguments(type_name)
    if not class_fqn or class_fqn == "" then
        return nil, nil
    end

    class_fqn = class_fqn:gsub("%[%]$", "")
    local simple_name = class_fqn:match("%$([^$]+)$") or class_fqn:match("[^%.]+$")
    local load_fqn = class_fqn:gsub("%$.*$", "")

    return load_fqn, simple_name
end

--- Set once the float fallback has been reported, so that it warns only once in a session.
local warned_float_fallback = false

--- Report, one time in a session, that a definition opens in the current window and not in
--- a float.
---@param message string
local function warn_float_fallback(message)
    if warned_float_fallback then
        return
    end
    warned_float_fallback = true
    vim.notify(message, vim.log.levels.WARN)
end

--- The goto-preview float API (`goto-preview.lib`), or nil when rmagatti/goto-preview is not
--- installed: the caller then opens the class in the current window (one warning per session).
---@return table|nil
local function goto_preview_lib()
    local ok, lib = pcall(require, "goto-preview.lib")
    if ok then
        return lib
    end
    warn_float_fallback(
        "[MapStruct] is_open_as_floating_win needs rmagatti/goto-preview: opening in the current window"
    )
    return nil
end

--- Show a loaded class buffer: in a goto-preview float when `opts.is_open_as_floating_win` is
--- set, else in the origin window. The fallback to the origin window (one warning per
--- session) is used when goto-preview is missing and when it cannot open the float, for
--- example because its `setup()` was not called.
---@param bufnr integer loaded buffer of the class
---@param location table LSP location of the class: its `uri`, and a `range` for the cursor when `position` is nil
---@param position integer[]|nil { line (1-indexed), col (0-indexed) } of the member; nil = the class itself
---@param opts table goto options
---@param origin_win integer window of the goto; the caller made sure that it is the current window
local function show_class_position(bufnr, location, position, opts, origin_win)
    local preview_lib = opts.is_open_as_floating_win and goto_preview_lib() or nil
    if preview_lib then
        -- goto-preview puts the cursor of the float on the position itself, so this does not
        -- depend on its `focus_on_open` option.
        local ok, preview_win = pcall(preview_lib.open_floating_win, bufnr, position or { 1, 0 })
        if ok then
            if position and type(preview_win) == "number" and vim.api.nvim_win_is_valid(preview_win) then
                vim.api.nvim_win_call(preview_win, function()
                    vim.cmd("normal! zz") -- Center the screen
                end)
            end
            return
        end
        -- With `ok` false, `preview_win` is the error message.
        warn_float_fallback(
            "[MapStruct] goto-preview could not open the float (is its setup() called?): "
                .. "opening in the current window. "
                .. tostring(preview_win)
        )
    end

    push_current_position_to_jumplist()
    vim.lsp.util.show_document(location, "utf-8", { focus = true })
    if position and vim.api.nvim_win_get_buf(origin_win) == bufnr then
        vim.api.nvim_win_set_cursor(origin_win, position)
        vim.api.nvim_win_call(origin_win, function()
            vim.cmd("normal! zz") -- Center the screen
        end)
    end
end

--- Open a Java class with JDTLS and navigate to a member of that class. A member that is not
--- declared in the class is searched in its supertypes (see `find_member_in_hierarchy`).
--- The answers are asynchronous: when the user has left `origin_win` in the meantime,
--- nothing is opened and the cursor does not move.
---@param class_fqn string
---@param simple_name string
---@param member_name string
---@param opts table
---@param pref { attribute_type?: "source"|"target", is_enum?: boolean }|nil mapping side hint
---@param origin_win integer window that was current when the goto started
local function open_class_member(class_fqn, simple_name, member_name, opts, pref, origin_win)
    jdtls_util.jdt_load_unique_class(class_fqn, function(class_result)
        if not class_result or not class_result.location then
            vim.notify("[MapStruct] Could not load class: " .. class_fqn, vim.log.levels.ERROR)
            return
        end
        if vim.api.nvim_get_current_win() ~= origin_win then
            return
        end

        local location = class_result.location
        local uri = location.uri or location.targetUri
        local bufnr = type(uri) == "string" and vim.uri.to_buf(uri) or nil
        if not bufnr or not pcall(vim.fn.bufload, bufnr) then
            vim.notify("[MapStruct] Could not load class: " .. class_fqn, vim.log.levels.ERROR)
            return
        end

        -- The search runs on the next tick, as before: the text of the buffer is in place then.
        vim.schedule(function()
            local start = { bufnr = bufnr, uri = uri, class_name = simple_name }
            find_member_in_hierarchy(start, member_name, pref, function(hit, searched_name)
                if vim.api.nvim_get_current_win() ~= origin_win then
                    return
                end

                if hit then
                    show_class_position(hit.bufnr, { uri = hit.uri }, { hit.line, hit.col }, opts, origin_win)
                    return
                end

                show_class_position(bufnr, location, nil, opts, origin_win)
                vim.notify(
                    string.format("[MapStruct] Field '%s' not found in class '%s'", member_name, searched_name),
                    vim.log.levels.WARN
                )
            end)
        end)
    end)
end

--- Jump directly to a field of a source method parameter when the owner is known.
---@param current_path table
---@param completion_ctx table
---@param opts table
---@param origin_win integer window that was current when the goto started
---@return boolean
local function navigate_to_direct_source_field(current_path, completion_ctx, opts, origin_win)
    if not completion_ctx or completion_ctx.attribute_type ~= "source" then
        return false
    end

    local source_root = get_direct_source_root(current_path.path)
    if not source_root then
        return false
    end

    local source = find_source_by_name(completion_ctx, source_root)
    if not source then
        return false
    end

    local class_fqn, simple_name = get_class_parts(source.type)
    if not class_fqn or not simple_name then
        return false
    end

    -- Direct source field: a `source` path, so prefer the getter.
    open_class_member(class_fqn, simple_name, current_path.member, opts, {
        attribute_type = "source",
        is_enum = completion_ctx.is_enum,
    }, origin_win)
    return true
end

--- Identifier node naming a formal parameter (its `name` field, else the last identifier
--- child — a parameter's name is the trailing identifier after its type).
---@param param TSNode
---@return TSNode|nil
local function parameter_name_node(param)
    local named = param:field("name")[1]
    if named then
        return named
    end
    local last
    for child in param:iter_children() do
        if child:type() == "identifier" then
            last = child
        end
    end
    return last
end

--- Find the declaration of a method parameter named `param_name` on the method whose
--- annotations/signature enclose the cursor. Treesitter-based (walk up to the enclosing
--- `method_declaration`, then scan its `formal_parameters`) so it is immune to the `(`
--- inside a multi-line annotation's `conditionExpression = "java(…)"` — a plain forward
--- text scan mistakes that paren for the parameter list and lands on the field named
--- inside the expression instead of the real parameter.
---@param bufnr integer
---@param param_name string
---@param row integer 0-indexed cursor row (inside the annotation)
---@param col integer 0-indexed cursor col
---@return integer|nil line_num 1-indexed
---@return integer|nil col 0-indexed
local function find_method_parameter_position(bufnr, param_name, row, col)
    local ok, parser = pcall(vim.treesitter.get_parser, bufnr, "java")
    if not ok or not parser then
        return nil, nil
    end
    local tree = parser:parse()[1]
    if not tree then
        return nil, nil
    end

    local node = tree:root():named_descendant_for_range(row, col, row, col)
    while node and node:type() ~= "method_declaration" and node:type() ~= "constructor_declaration" do
        node = node:parent()
    end
    if not node then
        return nil, nil
    end

    for child in node:iter_children() do
        if child:type() == "formal_parameters" then
            for param in child:iter_children() do
                local pt = param:type()
                if pt == "formal_parameter" or pt == "spread_parameter" then
                    local name_node = parameter_name_node(param)
                    if name_node and vim.treesitter.get_node_text(name_node, bufnr) == param_name then
                        local nrow, ncol = name_node:start()
                        return nrow + 1, ncol
                    end
                end
            end
        end
    end

    return nil, nil
end

--- Jump to the declaration of a source method parameter.
---@param params { bufnr?: integer, row?: integer, col?: integer }
---@param param_name string
---@return boolean
local function navigate_to_source_parameter(params, param_name)
    local bufnr = params.bufnr or vim.api.nvim_get_current_buf()
    local start_row = params.row or (vim.api.nvim_win_get_cursor(0)[1] - 1)
    local start_col = params.col or vim.api.nvim_win_get_cursor(0)[2]
    local line_num, col = find_method_parameter_position(bufnr, param_name, start_row, start_col)

    if not line_num then
        return false
    end

    push_current_position_to_jumplist()

    if vim.api.nvim_get_current_buf() ~= bufnr then
        vim.api.nvim_set_current_buf(bufnr)
    end

    vim.api.nvim_win_set_cursor(0, { line_num, col or 0 })
    vim.cmd("normal! zz")
    return true
end

--- Check whether a member is one of the current source method parameters.
---@param completion_ctx table
---@param member_name string
---@return boolean
local function is_source_parameter(completion_ctx, member_name)
    if not completion_ctx or completion_ctx.attribute_type ~= "source" then
        return false
    end

    for _, source in ipairs(completion_ctx.sources or {}) do
        if source.name == member_name then
            return true
        end
    end

    return false
end

---@param line string
---@param quote_idx integer
---@return boolean
local function is_escaped_quote(line, quote_idx)
    local slash_count = 0
    local idx = quote_idx - 1
    while idx >= 1 and line:sub(idx, idx) == "\\" do
        slash_count = slash_count + 1
        idx = idx - 1
    end
    return slash_count % 2 == 1
end

---@param line string
---@param start_idx integer
---@return integer|nil
local function find_left_quote(line, start_idx)
    for idx = math.min(start_idx, #line), 1, -1 do
        if line:sub(idx, idx) == '"' and not is_escaped_quote(line, idx) then
            return idx
        end
    end
    return nil
end

---@param line string
---@param start_idx integer
---@return integer|nil
local function find_right_quote(line, start_idx)
    for idx = math.max(start_idx, 1), #line do
        if line:sub(idx, idx) == '"' and not is_escaped_quote(line, idx) then
            return idx
        end
    end
    return nil
end

--- Check whether the cursor is inside a quoted string without touching Tree-sitter.
---@return boolean
local function is_cursor_inside_quoted_string()
    local _, col = unpack(vim.api.nvim_win_get_cursor(0))
    local line = vim.api.nvim_get_current_line()
    local cursor_idx = col + 1
    return find_left_quote(line, cursor_idx) ~= nil and find_right_quote(line, cursor_idx + 1) ~= nil
end

--- Check whether the current cursor is on a MapStruct path item that can own go-to-definition.
---@param params? { bufnr?: integer, row?: integer, col?: integer }
---@return boolean
function M.can_goto_path_item_definition(params)
    if not mapstruct.is_mapper_file(params and params.bufnr) then
        return false
    end

    if not is_cursor_inside_quoted_string() then
        return false
    end

    local current_path = get_mapping_path_under_cursor()
    if not current_path.member then
        return false
    end

    return mapstruct.is_in_mapping_context(params or {})
end

---@class GoToMapStructOptions
---@field is_open_as_floating_win (boolean|nil) open the definition in a float, default - false. Needs
--- rmagatti/goto-preview installed; without it the definition opens in the current window (one warning).

--- Go to the definition of the `@Mapping` / `@ValueMapping` path segment under the cursor.
--- The class lookup is asynchronous: the jump is dropped when the current window has changed
--- before the answer comes.
---@param opts GoToMapStructOptions|nil of options
function M.goto_path_item_definitions(opts)
    opts = opts or {}
    local origin_win = vim.api.nvim_get_current_win()
    local current_path = get_mapping_path_under_cursor()
    local params = opts.params or get_current_cursor_params()
    local lookup_params = get_lookup_params(params, current_path)

    if not current_path.member then
        vim.notify("[MapStruct] No path member found under cursor", vim.log.levels.WARN)
        return
    end

    local context_result = mapstruct.get_context(params)

    -- Mapping side (source→getter / target→setter) so the landing prefers the right
    -- accessor over the (snake_case, unreliable) field declaration in generated types.
    local pref = context_result.ok
            and context_result.value
            and {
                attribute_type = context_result.value.attribute_type,
                is_enum = context_result.value.is_enum,
            }
        or nil

    -- A @ValueMapping whose type is a default (non-enum) type — String/Integer/… — has a
    -- literal value, not an enum constant, so there is nothing to navigate to. Skip the
    -- (otherwise nonsensical) member search entirely.
    if pref and pref.is_enum and is_default_non_enum_type(value_mapping_type(context_result.value)) then
        vim.notify(
            "[MapStruct] @ValueMapping value maps to a non-enum type; no definition to open",
            vim.log.levels.INFO
        )
        return
    end

    if not current_path.path then
        if
            context_result.ok
            and is_source_parameter(context_result.value, current_path.member)
            and navigate_to_source_parameter(params, current_path.member)
        then
            return
        end
    end

    if context_result.ok and navigate_to_direct_source_field(current_path, context_result.value, opts, origin_win) then
        return
    end

    -- Get completions to find the class FQN that contains our member
    -- Note: get_completions internally calls get_context, so we don't need to call it separately
    mapstruct.get_completions(lookup_params, function(result, err)
        if err then
            vim.notify("[MapStruct] Failed to get completions: " .. err, vim.log.levels.ERROR)
            return
        end

        -- If no result, it means we're not in a valid @Mapping annotation context
        if not result then
            vim.notify("[MapStruct] Not in a valid @Mapping annotation", vim.log.levels.WARN)
            return
        end

        -- The server answers a path that does not resolve with an empty class name.
        if type(result.className) ~= "string" or result.className == "" then
            vim.notify("[MapStruct] No class information found", vim.log.levels.WARN)
            return
        end

        -- Extract the class FQN (remove inner class notation if present)
        local class_fqn = result.className:gsub("%$.*$", "")

        -- Get simple class name for field search (might be inner class)
        local simple_name = result.simpleName or result.className:match("[^%.]+$")

        -- Use jdtls to load the class (project sources, JAR dependencies, external libs)
        open_class_member(class_fqn, simple_name, current_path.member, opts, pref, origin_win)
    end)
end

return M
