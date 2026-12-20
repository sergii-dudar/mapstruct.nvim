# MapStruct Module - API Reference

Quick reference for the isolated MapStruct module API.

## Module Loading

```lua
local mapstruct = require("mapstruct")
```

## Request Flow - Start to Finish

How a completion request works (optimized for speed):

```
User types in @Mapping annotation
         ↓
┌────────────────────────────────────────────────────────────┐
│ 1. Context Analysis (context.lua) - ~1-5ms                │
│    • Uses Treesitter to parse Java AST                    │
│    • Finds @Mapping/@ValueMapping annotation              │
│    • Extracts source/target types and path expression     │
│    • Detects @MappingTarget from source code              │
│    • Returns nil if not valid → early exit                │
└────────────────────────────────────────────────────────────┘
         ↓
┌────────────────────────────────────────────────────────────┐
│ 2. Type Resolution (context.lua) - with caching           │
│    • Types from the imports of the mapper file            │
│    • jdtls verifies wildcard imports (cache, 5min|renew)  │
│    • Method Params Cache: file + imports + signature      │
│    • Auto-cleanup every 60s                               │
└────────────────────────────────────────────────────────────┘
         ↓
┌────────────────────────────────────────────────────────────┐
│ 3. Server Startup (server.lua) - only if not running      │
│    • Gets jdtls classpath from all project modules        │
│    • Filters SLF4J providers (logback, log4j, etc)        │
│    • Starts Java IPC server on Unix socket                │
└────────────────────────────────────────────────────────────┘
         ↓
┌────────────────────────────────────────────────────────────┐
│ 4. IPC Request (ipc_client.lua) - Unix socket             │
│    • Sends JSON request to Java server                    │
│    • Fast local communication (no network)                │
└────────────────────────────────────────────────────────────┘
         ↓
┌────────────────────────────────────────────────────────────┐
│ 5. Java Processing (IpcServer.java)                       │
│    • Loads classes using reflection                       │
│    • Extracts fields/getters/setters                      │
│    • Returns completion items                             │
└────────────────────────────────────────────────────────────┘
         ↓
┌────────────────────────────────────────────────────────────┐
│ 6. Result                                                  │
│    • Completions: [{name, type, kind}, ...]               │
│    • Enriched with context for consumers                  │
└────────────────────────────────────────────────────────────┘
```

### Key Components

**context.lua** - Fast context analysis

- Treesitter AST parsing (~1-5ms)
- Type resolution from the imports of the mapper file; jdtls verifies wildcard imports
- Method parameters cache (5min), for each file, its imports and the method signature
- Verified type name cache (5min) - avoids jdtls requests

**server.lua** - Server lifecycle

- JDTLS classpath integration
- SLF4J conflict filtering
- Unix socket IPC server

**ipc_client.lua** - Communication

- JSON-based protocol
- Async callbacks
- Request timeout handling

**jdtls-classpath-util.lua** - Classpath management

- Gets classpath from all project modules
- Multi-module support

### User Commands

```
:MapStructServerStart - Manually start server
:MapStructStatus      - Show server/cache status
:MapStructRestart     - Restart server
:MapStructStop        - Stop server
:MapStructPing        - Check connectivity
:checkhealth mapstruct - Check the plugins, the options, Java, jdtls and the server
```

## Initialization

### Default Options

The module comes with defaults from `mapstruct.config`. `jar_path` has no default: give it to `setup()`.

```lua
local defaults = require("mapstruct.config").get_defaults()
```

### `setup(opts)`

Initialize the module. `jar_path` is required. With lazy.nvim, put the options in the spec `opts`: lazy calls
`setup(opts)` when the plugin loads.

```lua
mapstruct.setup({
    jar_path = "~/path/to/mapstruct-path-explorer.jar", -- Required, no default
    classpath = "/custom/path",                         -- Optional fallback classpath
    log_level = "INFO",                                 -- Optional override
    log_file = "~/.local/share/nvim/mapstruct.log",     -- Optional override
})
```

**Options are merged with defaults** - you only need to specify what you want to override. All options are in
`lua/mapstruct/config.lua`.

**Returns:** `boolean` - success status

### No Auto-Initialization

The module does not initialize itself, because `jar_path` has no default. Until `setup()` succeeds,
`get_completions()` answers with an error text and the reason `"not_initialized"`, and it shows no notification.
The error text is the error of the failed `setup()` (for example `"jar_path not found: <path>"`), or
`"MapStruct is not initialized: call setup() with jar_path"` when `setup()` did not run.

### User Commands

User commands (`:MapStructStatus`, `:MapStructRestart`, `:MapStructStop`, `:MapStructPing`, `:MapStructServerStart`) are **automatically created** when the module loads.

## Core Functions

### `get_completions(params, callback)`

Get MapStruct field/method completions at cursor position.

```lua
mapstruct.get_completions({
    bufnr = 0,                           -- Optional: buffer number
    row = 10,                            -- Optional: 0-indexed row
    col = 20,                            -- Optional: 0-indexed column
}, function(result, error, reason)
    if error then
        print("Error:", error, reason)
        return
    end

    -- result.completions = [
    --   { name = "firstName", type = "java.lang.String", kind = "GETTER" },
    --   { name = "age", type = "int", kind = "FIELD" },
    --   ...
    -- ]
    -- result.className = "com.example.Person"
    -- result.simpleName = "Person"
    -- result.packageName = "com.example"

    for _, field in ipairs(result.completions) do
        print(field.name, field.type, field.kind)
    end
end)
```

**Field kinds:** `FIELD`, `GETTER`, `SETTER`, `PARAMETER`

**Reason:** when there is no result for an expected cause, the callback gets a third value:

- a context reason: `"not_java_file"`, `"not_in_string"`, `"not_in_mapping"`, `"jdtls_not_ready"`,
  `"invalid_path"`, `"invalid_context"`
- `"not_initialized"`: `setup()` did not succeed
- `"server_unavailable"`: the server does not run and could not start

It is `nil` for a real failure, for example `"Error exploring path: ..."`. For that error the request is sent
up to `path_retry_max_attempts` (3) times, with a delay that doubles from `path_retry_initial_delay_ms` (250 ms).

`params.cancel_token` is an optional table `{ cancelled = false }`. Set `cancelled = true` to drop the request:
the callback is then not called, and no more requests go to the server.

### `get_method_types(params, callback)`

Get the source parameters and the target type of the mapper method at a position.

```lua
mapstruct.get_method_types({ bufnr = 0, row = 10, col = 20 }, function(result, error)
    -- result.method_name = "toDto"
    -- result.sources = { { name = "user", type = "com.example.User" } }
    -- result.target_type = "com.example.UserDTO"
end)
```

### `resolve_path_type(params, callback)`

Get the Java type that a property path reaches. The error is set when the path does not resolve.

```lua
mapstruct.resolve_path_type({
    sources = { { name = "user", type = "com.example.User" } },
    path_expression = "user.address",
}, function(result, error)
    -- result.className = "com.example.Address"
end)
```

### `explore_type_source(params, callback)`

Ask the server where a type comes from (a jar or a folder of the classpath).

```lua
mapstruct.explore_type_source({ typeName = "com.example.User" }, function(result, error) end)
```

### `can_goto_path_definition(params)` and `goto_path_definition(opts)`

Go to the definition of the path segment under the cursor. See [PATH_GOTO.md](PATH_GOTO.md).

```lua
if mapstruct.can_goto_path_definition() then
    mapstruct.goto_path_definition({ is_open_as_floating_win = false })
end
```

### `get_context(params)`

Get completion context at cursor position (without querying server).

```lua
local ctx = mapstruct.get_context({
    bufnr = 0,
    row = 10,
    col = 20,
})

if ctx then
    -- ctx.sources = [{ name = "user", type = "com.example.User" }]
    -- ctx.class_name = "com.example.UserDTO"  (for target)
    -- ctx.path_expression = "address."
    -- ctx.attribute_type = "source" | "target"
    -- ctx.is_enum = false
    print("In @Mapping annotation:", ctx.attribute_type)
end
```

**Returns:** Context object or `nil`

## Server Control

### `get_status()`

Get module and server status.

```lua
local status = mapstruct.get_status()

-- status.initialized = true
-- status.server_running = true
-- status.server_starting = false
-- status.socket_path = "/tmp/mapstruct-ipc-12345.sock"
-- status.jar_path = "/path/to/jar"
-- status.ipc_connected = true
-- status.pending_requests = 0
-- status.jdtls_ready = true

print("Server running:", status.server_running)
print("jdtls ready:", status.jdtls_ready)
```

### `restart(callback)`

Restart the Java IPC server.

```lua
mapstruct.restart(function(success, err)
    if success then
        print("Server restarted")
    else
        print("Restart failed:", err)
    end
end)
```

### `stop(callback)`

Stop the Java IPC server.

```lua
mapstruct.stop(function()
    print("Server stopped")
end)
```

### `ping(callback)`

Ping the server to check connectivity.

```lua
mapstruct.ping(function(result, error)
    if error then
        print("Ping failed:", error)
    else
        print("Pong received:", vim.inspect(result))
    end
end)
```

## Utility Functions

### `is_in_mapping_context(params)`

Check if cursor is in a valid `@Mapping` or `@ValueMapping` annotation.

```lua
local is_valid = mapstruct.is_in_mapping_context({
    bufnr = 0,
    row = 10,
    col = 20,
})

if is_valid then
    print("Cursor is in @Mapping annotation")
end
```

**Returns:** `boolean`

### `is_mapper_file(bufnr)`

Check if buffer is a Java mapper file: a `.java` file whose class name matches one of the Lua patterns in `mapper_file_patterns`, default `{ "Mapper" }`. For a `jdt://` buffer the type name is used.

```lua
if mapstruct.is_mapper_file() then
    print("This is a mapper file")
end

-- Or check specific buffer
if mapstruct.is_mapper_file(5) then
    print("Buffer 5 is a mapper file")
end
```

**Returns:** `boolean`

### `is_initialized()`

Check if module has been initialized.

```lua
if not mapstruct.is_initialized() then
    mapstruct.setup({ jar_path = "..." })
end
```

**Returns:** `boolean`

### `set_log_level(level)`

Set log level for all MapStruct modules.

```lua
mapstruct.set_log_level("DEBUG")
-- or
mapstruct.set_log_level(vim.log.levels.DEBUG)
```

**Levels:** `"DEBUG"`, `"INFO"`, `"WARN"`, `"ERROR"` or numeric

## Complete Example

```lua
local mapstruct = require("mapstruct")

-- Initialize
if not mapstruct.setup({
    jar_path = vim.fn.expand("~/mapstruct-path-explorer.jar"),
    log_level = "INFO",
}) then
    print("Failed to initialize MapStruct")
    return
end

-- Create a mapping to get completions
vim.keymap.set("n", "<leader>mc", function()
    -- Check if in valid context
    if not mapstruct.is_in_mapping_context({}) then
        vim.notify("Not in @Mapping annotation")
        return
    end

    -- Get completions
    mapstruct.get_completions({}, function(result, err)
        if err then
            vim.notify("Error: " .. err, vim.log.levels.ERROR)
            return
        end

        -- Show completions in quickfix
        local items = {}
        for _, field in ipairs(result.completions or {}) do
            table.insert(items, {
                text = string.format("%s: %s (%s)",
                    field.name,
                    field.type,
                    field.kind
                ),
            })
        end

        vim.fn.setqflist(items)
        vim.cmd("copen")
    end)
end, { desc = "MapStruct: Get completions" })

```

## Error Handling

All async functions use error-first callbacks. `get_completions` adds a third value, `reason` (see above):

```lua
callback(result, error)
```

Common errors:

- `"MapStruct is not initialized: call setup() with jar_path"` - Call `setup()` first
- `"jar_path not found: <path>"` - The jar of the failed `setup()`
- `"Not in a valid MapStruct @Mapping context"` - Cursor not in annotation
- `"Server is not running: <cause>"` - The server failed to start. After a failed start there is no new start
  for 10 s; `:MapStructRestart` and `:MapStructServerStart` start at once
- `"Not connected"` - IPC connection lost
- `"timeout"` - Request took too long

## See Also

- `mapstruct.blink` - blink.cmp integration
