# The demo of the README. Render it with `demo/render.sh` (it builds the project and sets DEMO_PROJECT).
#
# The tape drives the Neovim of this machine with its real config, jdtls and mapstruct.nvim. Keys:
#   <C-Space>  show the completion menu       <CR>  accept the first entry
#   gD         path definition in a float     gd    go to the path definition
#   gr         references, with the @Mapping lines
#   <C-s>      save (jdtls then builds the mapper implementation again; `gr` reads it)
# After `Escape` there is always a `Sleep`: without it the terminal reads Escape and the next key as
# one Alt key.
Output demo.gif

Set Shell "bash"
Set FontFamily "CaskaydiaCove Nerd Font"
Set FontSize 36
Set Width 2560
Set Height 1440
Set Padding 0
Set TypingSpeed 40ms
Set Framerate 30

# Hidden: start the editor with the cursor on the mapping line of the first method, wait for jdtls,
# start the server of mapstruct.nvim.
Hide
Type "cd $DEMO_PROJECT && clear && nvim -i NONE '+call cursor(12, 5)' src/main/java/com/acme/order/OrderMapper.java" Enter
Sleep 30s
Type ":lua require('mapstruct'); vim.cmd('MapStructServerStart')" Enter
Sleep 10s
Show

# 1. a new @Mapping line: the source path, one segment at a time
Sleep 1s
Type "O"
Sleep 400ms
Type `@Mapping(source = "`
Sleep 500ms
Ctrl+Space
Sleep 1400ms
Enter
Sleep 400ms
Type "."
Sleep 1200ms
Enter
Sleep 400ms
Type "."
Sleep 1200ms
Enter
Sleep 600ms

# 2. the target property
Type `", target = "`
Sleep 400ms
Ctrl+Space
Sleep 1400ms
Enter
Sleep 600ms
Escape
Sleep 500ms

# 3. the enum constants of a @ValueMapping line, then save
Type "4j"
Sleep 300ms
Type "O"
Sleep 300ms
Type `@ValueMapping(source = "`
Sleep 400ms
Ctrl+Space
Sleep 1100ms
Type "S"
Sleep 700ms
Enter
Sleep 400ms
Type `", target = "`
Sleep 400ms
Ctrl+Space
Sleep 1100ms
Type "S"
Sleep 700ms
Enter
Sleep 600ms
Escape
Sleep 400ms
Ctrl+S
Sleep 1500ms

# 4. gD on the target path: its definition in a float
Type "4k$2h"
Sleep 600ms
Type "gD"
Sleep 2200ms
Type "q"
Sleep 800ms

# 5. gd on the source path: go to its definition; gr there: the references with the @Mapping line
Type "0f.;l"
Sleep 600ms
Type "gd"
Sleep 1600ms
Type "gr"
Sleep 2800ms
Enter
Sleep 2s

Hide
Type ":qa!" Enter
Sleep 2s
