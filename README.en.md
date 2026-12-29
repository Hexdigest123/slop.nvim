# slop.nvim

[Deutsche Version](README.md) · [English version](README.en.md)

`slop.nvim` is a plugin for Neovim. It brings many small helpers together in one plugin, so you do not have to install a separate plugin for every feature.

> **AI is optional.** Many features work without AI. For questions about code, edits, reviews, or commit messages, you need to configure an AI provider or agent.

## What is slop.nvim?

slop.nvim consists of small modules. You can use them individually or disable them. For example:

- **Term** starts and manages terminal sessions for your project.
- **Command** keeps your frequently used project commands in one place.
- **Todo** finds and searches TODO comments in your project.
- **Marks** saves files and positions you can return to later.
- **Color** previews colors directly in the editor.
- **Learn** teaches Slop with short tasks in a practice tab.
- **Ask, Edit, Review, Commit, and Doc** optionally help with AI-powered tasks.

Modules load when you need them. You do not have to enable every feature.

## How to install

You need **Neovim 0.12 or newer**, plus `git` and `curl`. `ripgrep` is optional and speeds up some project searches.

### With lazy.nvim or LazyVim

Create `~/.config/nvim/lua/plugins/slop.lua`:

```lua
return {
  "hexdigest123/slop.nvim",
  lazy = false, -- Modules still load on demand
  main = "slop",
  opts = {},
}
```

Then run `:Lazy sync` in Neovim and restart Neovim.

Check your setup with:

```vim
:Slop health
```

Use `:Slop modules` to see which modules are active. An AI provider that is not configured yet is only shown as a notice.

### Alternatively, with vim.pack

Add these lines to your Neovim configuration:

```lua
vim.pack.add({ "https://github.com/hexdigest123/slop.nvim" })
require("slop").setup({})
```

## Learn by doing

Run `:Slop learn`. Press `x` to fix the first word. A ✓ means you got it.
Press `Enter` to continue or `?` for a hint.

Use `:Slop learn list` to pick a lesson. Try `:Slop learn marks` to jump straight to marks.
Press `q` to leave. Slop remembers your place.

You edit sample text. Key drills show sample results. They work offline.
See `:help slop-learn` to add lessons for your own Neovim setup.

## Usage examples

These examples work without an AI setup. Click an image to play its short demo.

### Your own terminal sessions

Start a terminal session for tests:

```vim
:Slop term use tests
```

Later, switch to another terminal session without stopping the tests:

```vim
:Slop term use server
```

Each session keeps its output and working directory.

[![Terminal sessions in slop.nvim](media/previews/term.webp)](media/demos/term.mp4)

### Find TODOs in your project

Show all TODO comments in the project:

```vim
:Slop todo list
```

You can also filter the list. This example shows only TODOs by `ada` in changed files:

```vim
:Slop todo list author=ada changed
```

[![Search TODOs in your project](media/previews/todo.webp)](media/demos/todo.mp4)

### Run project commands

Save your frequent commands in `.nvim/commands.txt` in your project:

```text
git status --short
npm test
```

Then open the command picker:

```vim
:Slop command
```

Select a command and press **Enter**. Slop puts the command on the command line. You can edit it before running it. Press **Enter** again to run it, or **Esc** to cancel.

[![Project commands in slop.nvim](media/previews/command.webp)](media/demos/command.mp4)

### See colors directly in the editor

Simply write a color value in a file, for example:

```css
color: #123AFE;
background: rgba(255, 255, 255, .5);
```

Slop previews the color directly. Use `:Slop color toggle` to turn the preview on or off.

[![Color preview in slop.nvim](media/previews/color.webp)](media/demos/color.mp4)

## Custom configurations

You can change the defaults in the `opts` table. Each module is configured under its own name.

This complete LazyVim file shows a few options:

```lua
return {
  "hexdigest123/slop.nvim",
  lazy = false,
  main = "slop",
  opts = {
    ui = { picker = "builtin" },

    term = {
      layout = "split", -- "float", "split", or "vsplit"
    },

    marks = {
      keymaps = { menu = "<leader>jm" },
    },

    color = {
      keymaps = { toggle = "<leader>tc" },
      exclude = { "gitcommit" },
    },

    todo = false, -- Disable the module
  },
}
```

- `term.layout` controls where the terminal opens.
- `keymaps` changes or disables individual keys.
- `exclude` skips specific filetypes.
- `todo = false` disables the TODO module.

Options you do not mention keep their defaults. If you do not want to use AI features, set `ai = false` in `opts`. Restart Neovim after changing the plugin file.

You can find the overview and the most important options in Neovim with `:h slop`. The detailed module documentation is in the [`doc/`](doc/) folder.

> **Deutsch:** Die gleiche Übersicht findest du in der [deutschen Version](README.md#eigene-konfiguration).
