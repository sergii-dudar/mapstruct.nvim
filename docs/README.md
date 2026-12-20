# MapStruct Module - Isolated Java MapStruct Utility

This directory contains the isolated MapStruct completion module that can be used independently of any completion framework.

## Module Structure

```
lua/mapstruct/
├── init.lua               - Main module API (isolated from blink.cmp)
├── config.lua             - Shared defaults and option merging
├── context.lua            - Treesitter-based context extraction
├── server.lua             - Java IPC server lifecycle management
├── ipc_client.lua         - Unix domain socket IPC client
├── path_item_goto.lua     - Go to the field of a path segment
├── reference_finder.lua   - MapStruct-aware references (`gr`)
├── reference_resolver.lua - Treesitter helpers of reference_finder
└── blink.lua              - blink.cmp source (thin adapter)
```

## Features

- **Framework-independent**: Core logic is isolated from blink.cmp
- **Automatic server management**: Starts/stops Java server automatically
- **jdtls integration**: Uses jdtls for classpath resolution
- **Context detection**: Treesitter-based parsing of MapStruct annotations
- **Multi-parameter support**: Handles mappers with multiple source parameters
- **@MappingTarget support**: Correctly handles void return type mappers

## Usage

### Standalone Usage

```lua
local mapstruct = require("mapstruct")

-- Initialize first: jar_path is required (no default)
mapstruct.setup({
    jar_path = "~/custom/path/to/jar",
    log_level = "DEBUG",
})

-- Completions at the cursor
mapstruct.get_completions({}, function(result, err)
    if err then
        print("Error:", err)
        return
    end
    
    for _, field in ipairs(result.completions or {}) do
        print(field.name, field.type, field.kind)
    end
end)

-- Check if cursor is in a valid MapStruct context
local is_valid = mapstruct.is_in_mapping_context({
    bufnr = 0,
    row = vim.api.nvim_win_get_cursor(0)[1] - 1,
    col = vim.api.nvim_win_get_cursor(0)[2],
})

-- Get completions
mapstruct.get_completions({
    bufnr = 0,
    row = vim.api.nvim_win_get_cursor(0)[1] - 1,
    col = vim.api.nvim_win_get_cursor(0)[2],
}, function(result, err)
    if err then
        print("Error:", err)
        return
    end

    -- result.completions: array of { name, type, kind }
    -- result.className: fully qualified class name
    -- result.simpleName: simple class name
    -- result.packageName: package name
    for _, field in ipairs(result.completions or {}) do
        print(field.name, field.type, field.kind)
    end
end)

-- Get server status
local status = mapstruct.get_status()
print("Server running:", status.server_running)
print("jdtls ready:", status.jdtls_ready)

-- Restart server
mapstruct.restart(function(success)
    print("Restart:", success)
end)

-- Stop server
mapstruct.stop()
```

### With blink.cmp

The `mapstruct.blink` module is a thin wrapper that adapts the isolated module for blink.cmp:

```lua
-- In blink.cmp config
sources = {
    providers = {
        mapstruct = {
            name = "mapstruct",
            module = "mapstruct.blink",
            opts = {
                -- Usually the options go in the lazy.nvim spec `opts`. Defaults: lua/mapstruct/config.lua.
                log_level = "INFO",
            },
        },
    },
}
```

## API Reference

### `setup(opts)`

Initialize the MapStruct module.

**Parameters:**

- `opts.jar_path` (string, required): Path to mapstruct-path-explorer.jar
- `opts.use_jdtls_classpath` (boolean, default: true): Use jdtls for classpath
- `opts.java_cmd` (string, default: "java"): Java command
- `opts.classpath` (string, optional): Manual classpath (fallback)
- `opts.log_level` (string, optional): Log level ("DEBUG", "INFO", "WARN", "ERROR")
- `opts.log_file` (string, default: `stdpath("log")/mapstruct.nvim-server.log`): Java server log file path
- `opts.picker_layout` (string, default: "vertical"): Snacks layout of the references picker
- `opts.project_search_scope` (string or false, default: false): jdtls search scope for `gr` in project files, e.g. "projectOnly"
- `opts.test_path_patterns` (string[], default: `{ "/test/" }`): Lua patterns, in lowercase, for test files of the references picker
- `opts.mapper_file_patterns` (string[], default: `{ "Mapper" }`): Lua patterns for the class names of mapper files

**Returns:** boolean (success)

### `get_completions(params, callback)`

Get MapStruct completions at cursor position.

**Parameters:**

- `params.bufnr` (number, default: current buffer): Buffer number
- `params.row` (number, default: cursor row): 0-indexed row
- `params.col` (number, default: cursor col): 0-indexed column
- `callback(result, error, reason)`: Callback function

**Callback parameters:**

- `result.completions`: Array of `{ name, type, kind }`
    - `kind`: "FIELD", "GETTER", "SETTER", or "PARAMETER"
- `result.className`: Fully qualified class name
- `result.simpleName`: Simple class name
- `result.packageName`: Package name
- `error`: Error message or nil
- `reason`: why there is no result for an expected cause (for example `"not_in_mapping"`,
  `"jdtls_not_ready"`, `"server_unavailable"`), or nil. See [API.md](API.md)

### `get_context(params)`

Get completion context at cursor position.

**Parameters:**

- `params.bufnr`, `params.row`, `params.col` (same as `get_completions`)

**Returns:** Context object or nil

- `sources`: Array of `{ name, type }` for source parameters
- `class_name`: Target class name (for target attribute)
- `path_expression`: Current path being typed
- `attribute_type`: "source" or "target"
- `is_enum`: boolean (for @ValueMapping)

### `get_status()`

Get module and server status.

**Returns:** Status object

- `initialized`: boolean
- `server_running`: boolean
- `server_starting`: boolean
- `socket_path`: string or nil
- `jar_path`: string or nil
- `ipc_connected`: boolean
- `pending_requests`: number
- `jdtls_ready`: boolean

### `is_in_mapping_context(params)`

Check if cursor is in a valid MapStruct @Mapping annotation.

**Parameters:**

- `params` (same as `get_completions`)

**Returns:** boolean

### `is_mapper_file(bufnr)`

Check if file is a Java mapper file: a `.java` file whose class name matches one of the Lua patterns in `mapper_file_patterns`, default `{ "Mapper" }`.

**Parameters:**

- `bufnr` (number, default: current buffer)

**Returns:** boolean

### `restart(callback)`

Restart the Java server.

**Parameters:**

- `callback(success)`: Optional callback

### `stop(callback)`

Stop the Java server.

**Parameters:**

- `callback()`: Optional callback

### `ping(callback)`

Ping the server to check connectivity.

**Parameters:**

- `callback(result, error)`: Callback function

### `set_log_level(level)`

Set log level for all MapStruct modules.

**Parameters:**

- `level` (string or number): "DEBUG", "INFO", "WARN", "ERROR" or numeric level

## Dependencies

- [reef.nvim](https://github.com/sergii-dudar/reef.nvim) - shared helpers: `reef.java.classpath` (jdtls classpath),
  `reef.log` (logging) and others
- `nvim-jdtls` - Java LSP (optional, for automatic classpath)
- Java 25+ - For Unix domain socket support

## Architecture

The module is designed with clear separation of concerns:

1. **init.lua**: Public API, coordinates all components
2. **context.lua**: Treesitter parsing, type resolution with the imports of the file and jdtls
3. **server.lua**: Java process management, classpath building
4. **ipc_client.lua**: Low-level IPC communication, connection management

This separation allows:

- Using the core functionality without blink.cmp
- Testing components independently
- Reusing IPC infrastructure for other tools
- Easy integration with other completion frameworks

## Examples

See `lua/mapstruct/blink.lua` for a complete integration example with blink.cmp.

For standalone usage examples, see the specs in `tests/mapstruct/`.
