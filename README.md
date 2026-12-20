# slop.nvim

My fun plugin where I just add slop features instead of relying on unmaintained third-party plugins.

> [!WARNING]
> **The shipped Mistral `codestral-latest` defaults stop working after December 31, 2026.** Choose a [shared provider](#choose-an-ai-provider) or use [local completion](#mix-providers-by-module).

## Modules

| Module     | What it does                                                     | Help                 |
| ---------- | ---------------------------------------------------------------- | -------------------- |
| `ask`      | Ask about the project and jump to code cited in the answer       | `:h slop-ask`        |
| `complete` | AI ghost-text completion (or nvim-cmp source)                    | `:h slop-complete`   |
| `commit`   | AI commit message as ghost text in `git commit` / `:Git commit`  | `:h slop-commit`     |
| `edit`     | Select code, describe a change, review the inline diff           | `:h slop-edit`       |
| `rest`     | Run requests from any `.http` file in the project                | `:h slop-rest`       |
| `cloak`    | Mask secrets on screen and keep them away from the AI            | `:h slop-cloak`      |
| `term`     | Floating terminal                                                | `:h slop-term`       |
| `command`  | Search saved project commands and edit them on the `:!` line     | `:h slop-command`    |
| `marks`    | Per-project file marks to jump between (like harpoon)            | `:h slop-marks`      |
| `todo`     | Highlight and list TODO/FIX/HACK comments                        | `:h slop-todo`       |
| `progress` | LSP and AI progress in a corner float (like fidget)              | `:h slop-progress`   |
| `context`  | Sticky enclosing function/class lines at the top                 | `:h slop-context`    |
| `doc`      | AI-written doc comments, reviewed as an inline diff              | `:h slop-doc`        |

## Requirements

- Neovim 0.12+
- `curl` and `git`
- Optional: `rg` (ripgrep) for faster project searches in Ask
- For AI features: an API endpoint or an ACP agent on `$PATH`. You can also [turn AI off](#use-slop-without-ai).

## Install (lazy.nvim / LazyVim)

```lua
return { "hexdigest123/slop.nvim" }
```

Modules load on demand. After updating Slop, restart Neovim to pick up new modules and shortcuts.

With no AI settings, Edit uses `vibe-acp` and the other AI features use Mistral (`MISTRAL_API_KEY`). To choose one provider for everything, put one of the `ai` blocks below in `opts`. With `vim.pack`, pass the same options to `require("slop").setup({...})`.

### Use slop without AI

Save this in your plugin configuration:

```lua
return { "hexdigest123/slop.nvim", opts = { ai = false } }
```

`ai = { enabled = false }` does the same and lets you keep provider settings. Both disable Ask, Complete, Commit, Edit, Doc and REST's AI actions. The HTTP client, terminal, project commands, marks, TODOs, cloak, context and LSP progress still work. `:Slop modules enable` cannot override the switch.

### Project shell commands

Run `:Slop command edit` to open `.nvim/commands.txt` in the current project. Save one command per line:

```text
git status --short
npm run build
npm test
```

Press `<leader>!` or run `:Slop command` and type to search. Press **Enter** to put the selection on the command line, for example `:!npm test`. Review or edit it, then press **Enter** again to run it or **Esc** to cancel.

### Choose an AI provider

**Anthropic API** — set `ANTHROPIC_API_KEY` in Neovim's environment.

```lua
return {
  "hexdigest123/slop.nvim",
  opts = {
    ai = {
      provider = "api",
      api = { service = "anthropic", model = "claude-sonnet-4-6" },
    },
  },
}
```

**OpenRouter API** — replace the `ai` block above. Set `OPENROUTER_API_KEY` and use a model ID available to your account.

```lua
ai = {
  provider = "api",
  api = { service = "openrouter", model = "anthropic/claude-sonnet-4.6" },
}
```

Slop fills in the endpoint and authentication headers for these services. `api_key = "WORK_API_KEY"` reads a different environment variable. You can also use a function that returns a key. Never paste the key itself into the config.

**ACP (Agent Client Protocol)** — install and sign in to the agent first. Pick one command. Each argument is a separate string.

```lua
-- OpenCode 2 (use "opencode" if that's your executable)
ai = { provider = "acp", acp = { "opencode2", "acp" } }

-- Mistral Vibe
ai = { provider = "acp", acp = { "vibe-acp" } }
```

The agent handles model selection and authentication. Use `acp = { cmd = { "vibe-acp" }, init_timeout = 90000 }` for additional options. Configure the agent's own file and command permissions too: slop can only reject actions the agent asks about.

### Mix providers by module

`ask`, `edit`, `complete`, `commit`, `doc` and `rest` all accept the same `provider`, `api` and `acp` options. A module can select the other shared block or supply its own. For example, use OpenCode for most tasks, Anthropic for Doc, and a local Ollama model for completion (`ollama pull qwen2.5-coder:7b`):

```lua
opts = {
  ai = {
    provider = "acp",
    acp = { "opencode2", "acp" },
    api = { service = "anthropic", model = "claude-sonnet-4-6" },
  },
  doc = { provider = "api" },
  complete = {
    provider = "api",
    api = {
      kind = "fim", service = "ollama", model = "qwen2.5-coder:7b",
      url = "http://localhost:11434/v1/completions", api_key = false,
    },
  },
}
```

Completion runs as you type. A chat API or ACP agent can fill in the middle, but may be slow or expensive. `complete = false` disables it. Commit normally runs on opening an empty commit message; use `commit = { auto = false }` for manual generation.

Run `:checkhealth slop` to check the selected providers. See `:h slop-ai` for advanced options and existing named configurations.

### Ask about code

Press **`<leader>aq`**, type **Where is the implementation of the clock?** and press **Enter**. Or run `:SlopAsk Where is the implementation of the clock?`.

Ask searches the project and includes nearby code, Tree-sitter scope, diagnostics and LSP symbols when available. It sends one request per question and streams the answer into a Markdown split. ACP agents can use their own tools to inspect the project.

A response might say “The clock starts in `src/clock.lua:42:5`.” Once the answer finishes, press **Enter** on that line to jump to line 42, column 5. Use `]r` / `[r` to move between references, `gq` to open them in quickfix, and `q` to close. `:Slop ask open` brings the answer back.

Press **`a`** in the answer split to ask a follow-up like **Who calls it?** After jumping to code or closing the split, use `:Slop ask followup Who calls it?` in the same project. Ask includes up to four previous exchanges. To start fresh, run `:SlopAsk` or press `<leader>aq` from a source buffer.

### nvim-cmp users

nvim-cmp maps its keys over slop's: a key both map (`<C-y>`, `<C-n>`, `<C-p>`, `<C-e>`) runs cmp's mapping first and reaches slop only when cmp passes it on (with cmp's preset: `<C-y>` and `<C-e>` while the menu is closed, `<C-n>` and `<C-p>` never). To let slop's ghost text go first, wrap your cmp mappings:

```lua
local slop = require("slop").complete
mapping = {
  ["<C-y>"] = slop.cmp_map("accept", cmp.mapping.confirm({ select = true })),
  ["<C-n>"] = slop.cmp_map("next", cmp.mapping.select_next_item()),
  ["<C-p>"] = slop.cmp_map("prev", cmp.mapping.select_prev_item()),
  ["<C-e>"] = slop.cmp_map("dismiss", cmp.mapping.abort()),
}
```

### Local development

```lua
return { dir = "~/Projects/slop.nvim", opts = {} }
```

## Help

Everything is documented in Neovim's help:

| Command              | Shows                                                                 |
| -------------------- | --------------------------------------------------------------------- |
| `:h slop`            | Setup, every config option, commands, keymaps, events, project folder |
| `:h slop-ai`         | Global off switch, API and ACP examples, per-module overrides          |
| `:h slop-<module>`   | One module: its keymaps, commands, options and examples               |
| `:checkhealth slop`  | Per module: config errors, API keys (set or not), agents on `$PATH`   |
| `:Slop modules`      | Which modules are enabled and loaded                                  |
| `:Slop log`          | slop's log (raise detail with `opts = { log = { level = "debug" } }`) |

Every keymap can be changed or turned off under the module's `keymaps` table, e.g.
`opts = { term = { keymaps = { toggle = "<C-\\>" } } }` or `toggle = false` (see `:h slop-keymaps`).
