# mapstruct.nvim

[MapStruct](https://mapstruct.org/) support for Java in Neovim, close to the MapStruct plugin of IntelliJ IDEA.

![Completion in @Mapping and @ValueMapping, a path definition in a float, references with @Mapping](demo/demo.gif)

## Features

- **Path completion** in `@Mapping(source = "...", target = "...")` and `@ValueMapping`, as a
  [blink.cmp](https://github.com/saghen/blink.cmp) source. Nested paths, collections, records, builders, several
  source parameters and `@MappingTarget`.
- **Go to definition** of each path segment, also in a float with
  `goto_path_definition({ is_open_as_floating_win = true })`. The float needs
  [goto-preview](https://github.com/rmagatti/goto-preview).
- **References that know MapStruct**: on a field, `gr` also shows the `@Mapping` lines that map it.
- **Method types** for other tools: the source parameters and the target type of a mapper method.

Completion and go to definition work only in Java files whose class name matches the `mapper_file_patterns`
option. The default is `{ "Mapper" }`. `gr` works in each Java file.

## How it works

Treesitter finds the mapping under the cursor. A small Java server,
[mapstruct-path-explorer](https://github.com/sergii-dudar/mapstruct-path-explorer), resolves the types on the
project classpath that it gets from jdtls. Neovim talks to the server over a Unix socket. The plugin starts the
server when it is necessary and stops it when Neovim exits.

## Performance

The plugin is made for speed: the completion must keep up with your typing and must never block the editor.

- **A lightweight server.** The Java server is very light, cheap and fast. I made it for this one task, with the
  goal to be as light and as fast as possible.
- **One server for each Neovim, on demand.** The server starts one time, at the first request that needs it, and
  stays in memory. Each completion is one small request to it. The request is very cheap, and the answer comes
  instantly: approximately 1 ms with warm caches.
- **A local Unix socket.** Neovim and the server send JSON lines over a socket, without HTTP.
- **Treesitter in Neovim.** The plugin finds the annotation, the method and the path in the syntax tree of the buffer.
- **Asynchronous completion.** The type lookups of a completion run asynchronously, and you can type while they
  run. Two steps are synchronous: the server start reads the classpath from jdtls one time, and the plugin asks
  jdtls if it is ready until jdtls says yes.
- **Caches.** The types of each mapper method and the results of the type lookups stay in memory for 5 minutes
  after their last use, so the next completion in the mapper is faster.

| Step (demo project)                     | Time               |
| --------------------------------------- | ------------------ |
| ping                                    | 0.1 ms             |
| completion, warm caches                 | approximately 1 ms |
| first completion, with the server start | 0.4–0.6 s          |

I measured these times with the demo project (see [Demo](#demo)) on an Apple M1 Pro: the median of 50 runs, and
the range of three server starts. In a large project, the first completion can take more time.
`:checkhealth mapstruct` shows the ping time on your machine.

## Origin

This plugin is an extraction of working code from my personal Neovim config
([dotfiles](https://github.com/sergii-dudar/dotfiles/tree/master/nvim/.config/nvim)). I used this code there every day
before I moved it to its own repository.

## Requirements

- Neovim 0.13 (the version I use and test with) and the Java Treesitter parser.
- jdtls, attached to the project. For the best experience, keep its incremental build on
  (`java.autobuild.enabled = true`, the default of jdtls). Each change in your classes is then available to the
  server almost instantly after you save the file.
- Java 25 or later, for the server.
- [blink.cmp](https://github.com/saghen/blink.cmp), [snacks.nvim](https://github.com/folke/snacks.nvim) and
  [reef.nvim](https://github.com/sergii-dudar/reef.nvim).
- Optional: [goto-preview](https://github.com/rmagatti/goto-preview), for go to definition in a float.

## Install

1. Add the plugin and the blink.cmp source ([lazy.nvim](https://github.com/folke/lazy.nvim)):

   ```lua
   {
       "sergii-dudar/mapstruct.nvim",
       lazy = true, -- loads at the first require("mapstruct...")
       dependencies = { "sergii-dudar/reef.nvim" },
       opts = {
           jar_path = "~/tools/java-extensions/mapstruct/mapstruct-path-explorer.jar", -- required, see step 2
       },
   },
   {
       "saghen/blink.cmp",
       opts = {
           sources = {
               per_filetype = { java = { inherit_defaults = true, "mapstruct" } },
               providers = {
                   mapstruct = { name = "mapstruct", module = "mapstruct.blink", async = true },
               },
           },
       },
   },
   ```

2. Build the server jar with the script of the plugin (here in the lazy.nvim plugin folder):

   ```bash
   ~/.local/share/nvim/lazy/mapstruct.nvim/scripts/install_mapstruct_path_explorer_server.sh
   ```

   The script clones
   [mapstruct-path-explorer](https://github.com/sergii-dudar/mapstruct-path-explorer) into
   `~/tools/java-extensions/mapstruct/`, builds it and copies the jar to
   `~/tools/java-extensions/mapstruct/mapstruct-path-explorer.jar`. Run it again to update the server.

3. Optional: map go to definition and references, for example in `after/ftplugin/java.lua`:

   ```lua
   vim.keymap.set("n", "gd", function()
       local mapstruct = require("mapstruct")
       local cursor = vim.api.nvim_win_get_cursor(0)
       local params = { bufnr = vim.api.nvim_get_current_buf(), row = cursor[1] - 1, col = cursor[2] }
       if mapstruct.is_mapper_file() and mapstruct.can_goto_path_definition(params) then
           mapstruct.goto_path_definition()
           -- or, to see the definition in a preview:
           -- mapstruct.goto_path_definition({ is_open_as_floating_win = true })
       else
           vim.lsp.buf.definition()
       end
   end, { buffer = true })

   vim.keymap.set("n", "gr", function()
       require("mapstruct.reference_finder").find_references()
   end, { buffer = true })
   ```

## Options

The main options, with their defaults. Only `jar_path` is required:

```lua
opts = {
    jar_path = nil, -- required: the server jar
    java_cmd = "java", -- Java 25 or later
    use_jdtls_classpath = true, -- take the project classpath from jdtls
    log_level = vim.log.levels.WARN,
    picker_layout = "vertical", -- Snacks layout of the references picker
    project_search_scope = false, -- jdtls search scope for `gr` in project files, e.g. "projectOnly"
    test_path_patterns = { "/test/" }, -- Lua patterns, in lowercase, for test files (hidden until <C-t>)
    mapper_file_patterns = { "Mapper" }, -- Lua patterns for the class names of mapper files
}
```

All options are in [lua/mapstruct/config.lua](lua/mapstruct/config.lua).

## Commands

`:MapStructStatus`, `:MapStructRestart`, `:MapStructStop`, `:MapStructPing`, `:MapStructServerStart`.

`:checkhealth mapstruct` checks the plugins, the options, the jar, Java, jdtls and the server. When the server
runs, it also shows the time of one ping to the server.

If something does not work, start with `:checkhealth mapstruct` and `:MapStructStatus`. Then look at the logs in
`stdpath("log")`:
`mapstruct.nvim.log` (Neovim side) and `mapstruct.nvim-server.log` (server side).

## Tests

Run `busted` in the repo root. The specs use the shared test helper of reef.nvim. If reef.nvim is not in
`~/tools/nvim.projects/reef.nvim` or in the lazy.nvim folder, set `REEF_PATH` to its folder.

## Demo

`demo/render.sh` renders the GIF again with [VHS](https://github.com/charmbracelet/vhs). The tape
`demo/demo.tape` drives a real Neovim with jdtls and blink.cmp, with the keys of my config. The demo project
uses MapStruct 1.6.3: it and its processor must be in the local Maven repository.

## Common questions

### Does the completion work when the project is not compiled?

Yes. You do not have to run `mvn compile` or a Gradle build, and the code can have errors.

- **The mapper** does not have to compile, and you do not have to save it. The plugin reads it with Treesitter,
  directly from the buffer.
- **The model classes** are the only compiled code that the plugin uses. The Java server reads their fields and
  methods from the class files with reflection, without `javap`. jdtls makes these files when it opens the project
  and each time you save a class, also when the class has errors.
- **A new field** in a model is in the completion approximately 1 second after you save the model. The server reads
  the classes again for each request, so a restart is not necessary.

This is reliable during normal development. A test with the real jdtls and a Maven project that was never compiled
gave the correct completion in each of these states:

- a new project, without a `target` folder
- a mapper with an annotation that is not closed, or with an unknown type
- a model with a type error or a syntax error
- a different class that does not compile

There are two limits:

- jdtls must compile the models. If you set `java.autobuild.enabled` to `false`, you get "Class not found" until you
  compile the project.
- The method below the `@Mapping` must be complete. For example, without the `;` at its end, Treesitter can join it
  with the next method, and the completion is empty.

## Limitations

### Completion works only with blink.cmp

I made the plugin for [blink.cmp](https://github.com/saghen/blink.cmp): it is the completion engine that I use, and
it is the easiest one to integrate. Go to definition and references do not use blink.cmp.

Support for the built-in completion of Neovim or for nvim-cmp is possible, but it needs a small LSP wrapper around
[`get_completions`](docs/API.md#get_completionsparams-callback). You can make it, for example, with
[none-ls.nvim](https://github.com/nvimtools/none-ls.nvim). At this time I am the only user of the plugin, so I do not
plan this work.

## Known issues

### "Class not found" after you add a library

```
[MapStruct] Error exploring path: Class not found: com.example.Money
```

The server gets the project classpath one time, at its start from jdtls. If you add a library to the project after that, the
server does not know the library. There are two solutions.

**Restart the server with the command:**

1. Update the project in jdtls, for example with `:JdtUpdateConfig` of nvim-jdtls.
2. Run `:MapStructRestart`.

The new server reads the current classpath from jdtls.

**Restart the server with a hook:** jdtls sends the event `ClasspathUpdated` (type 100) when the classpath changes,
for example after a project update. This hook clears the cache and stops the server. The next request starts the
server again with the new classpath. Add it to your Neovim config:

```lua
local previous = vim.lsp.handlers["language/eventNotification"]
vim.lsp.handlers["language/eventNotification"] = function(err, result, ctx)
    if result and result.eventType == 100 and package.loaded["mapstruct"] then
        require("reef.java.classpath").clear_cache()
        require("mapstruct").stop()
    end
    if previous then
        return previous(err, result, ctx)
    end
end
```

## More

- [API](docs/API.md), [blink.cmp source](docs/BLINK_SOURCE.md), [path goto](docs/PATH_GOTO.md),
  [completion example](docs/COMPLETION_EXAMPLE.md).

**Status: stable beta.** I use the plugin every day, and it has automated tests. The API can still change.

