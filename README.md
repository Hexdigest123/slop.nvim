# slop.nvim

My fun plugin where I just add slop features instead of relying on unmaintained third-party plugins.

> [!NOTE]
> **AI is opt-in.** Slop starts with no provider, model, or agent selected. Run `:Slop health` for setup links, or jump to the [LazyVim examples](#install-lazynvim--lazyvim). If you previously relied on a built-in model or agent, configure it explicitly after updating.

## Modules

**Click a preview to watch a short, silent MP4.** All 15 demos use Neovim with a sample shipping project called Parcel. AI replies come from a local mock, REST runs against a local API, and all credentials are fictitious.

[Install](#install-lazynvim--lazyvim) · [Configure AI](#choose-an-ai-provider) · [Use without AI](#use-slop-without-ai) · [Help](#help)

| Demo | Module | What to try |
| --- | --- | --- |
| [<img src="media/previews/ask.webp" alt="Watch Ask preview sources and jump to a citation" width="220">](media/demos/ask.mp4?raw=true) | **Ask** · [0:11](media/demos/ask.mp4?raw=true)<br>[`:h slop-ask`](doc/slop-ask.txt) | Preview the selected code, ask a question, then jump to a cited line.<br>`:8,12Slop ask preview How is shipping priced?` |
| [<img src="media/previews/complete.webp" alt="Watch an inline completion and inspect its sources" width="220">](media/demos/complete.mp4?raw=true) | **Complete** · [0:08](media/demos/complete.mp4?raw=true)<br>[`:h slop-complete`](doc/slop-complete.txt) | Accept ghost text with `<C-y>` and see which buffers contributed. Also supports nvim-cmp.<br>`:Slop complete sources` |
| [<img src="media/previews/commit.webp" alt="Watch a staged diff become a commit subject" width="220">](media/demos/commit.mp4?raw=true) | **Commit** · [0:10](media/demos/commit.mp4?raw=true)<br>[`:h slop-commit`](doc/slop-commit.txt) | Inspect the staged diff and generate a commit message. Set `commit.auto = false` to preview before generation.<br>`:Slop commit preview` |
| [<img src="media/previews/edit.webp" alt="Watch an inline change, pending reviews and acceptance" width="220">](media/demos/edit.mp4?raw=true) | **Edit** · [0:10](media/demos/edit.mp4?raw=true)<br>[`:h slop-edit`](doc/slop-edit.txt) | Describe a change to selected code, inspect the diff and jump between pending reviews.<br>`:Slop edit reviews` |
| — | **Review**<br>[`:h slop-review`](doc/slop-review.txt) | Comment on code or let the AI review your changes, then accept or reject a fix for each comment.<br>`:Slop review` |
| — | **Provider**<br>[`:h slop-provider`](doc/slop-provider.txt) | Switch every AI module to another provider at once and see tokens and costs.<br>`:Slop provider` |
| [<img src="media/previews/rest.webp" alt="Watch a two-step HTTP request chain" width="220">](media/demos/rest.mp4?raw=true) | **REST** · [0:08](media/demos/rest.mp4?raw=true)<br>[`:h slop-rest`](doc/slop-rest.txt) | Preview dependencies in a `.http` file, then run them and inspect the JSON response.<br>`:Slop rest plan` |
| [<img src="media/previews/cloak.webp" alt="Watch Cloak mask shell exports and multiline secrets" width="220">](media/demos/cloak.mp4?raw=true) | **Cloak** · [0:08](media/demos/cloak.mp4?raw=true)<br>[`:h slop-cloak`](doc/slop-cloak.txt) | Mask sensitive exports in `.zshrc` and multiline values. Reveal a single line until the cursor moves.<br>`:Slop cloak preview_line` |
| [<img src="media/previews/term.webp" alt="Watch two named terminal sessions retain their output" width="220">](media/demos/term.mp4?raw=true) | **Term** · [0:13](media/demos/term.mp4?raw=true)<br>[`:h slop-term`](doc/slop-term.txt) | Switch between project shells without stopping their jobs or losing scrollback.<br>`:Slop term use tests` |
| [<img src="media/previews/command.webp" alt="Watch a saved command prompt for a quoted argument" width="220">](media/demos/command.mp4?raw=true) | **Command** · [0:09](media/demos/command.mp4?raw=true)<br>[`:h slop-command`](doc/slop-command.txt) | Find a named project command, enter an argument and review the editable `:!` line before running it.<br>`:Slop command` |
| [<img src="media/previews/marks.webp" alt="Watch a named mark set and a jump between files" width="220">](media/demos/marks.mp4?raw=true) | **Marks** · [0:10](media/demos/marks.mp4?raw=true)<br>[`:h slop-marks`](doc/slop-marks.txt) | Group files by task, open the quick menu and jump back to your saved position.<br>`:Slop marks set shipping` |
| [<img src="media/previews/todo.webp" alt="Watch TODOs filtered by author and Git changes" width="220">](media/demos/todo.mp4?raw=true) | **Todo** · [0:09](media/demos/todo.mp4?raw=true)<br>[`:h slop-todo`](doc/slop-todo.txt) | Highlight comments and filter the project list or quickfix by author and changed files.<br>`:Slop todo list author=ada changed` |
| [<img src="media/previews/progress.webp" alt="Watch one running edit get cancelled and appear in history" width="220">](media/demos/progress.mp4?raw=true) | **Progress** · [0:10](media/demos/progress.mp4?raw=true)<br>[`:h slop-progress`](doc/slop-progress.txt) | Track LSP and AI work, cancel a supported Slop task and check the outcome in history.<br>`:Slop progress cancel` |
| [<img src="media/previews/context.webp" alt="Watch pinned scope headers and the enclosing scope picker" width="220">](media/demos/context.mp4?raw=true) | **Context** · [0:09](media/demos/context.mp4?raw=true)<br>[`:h slop-context`](doc/slop-context.txt) | Keep enclosing lines visible while scrolling, then navigate to a parent scope.<br>`:Slop context pick` |
| [<img src="media/previews/doc.webp" alt="Watch a parameter check and a reviewed documentation update" width="220">](media/demos/doc.mp4?raw=true) | **Doc** · [0:10](media/demos/doc.mp4?raw=true)<br>[`:h slop-doc`](doc/slop-doc.txt) | Compare LuaLS, LDoc or JSDoc parameters with the signature, review a generated comment and check again.<br>`:Slop doc check` |
| [<img src="media/previews/hello.webp" alt="Watch Hello greet a user and run a module contract test" width="220">](media/demos/hello.mp4?raw=true) | **Hello** · [0:09](media/demos/hello.mp4?raw=true)<br>[`:h slop-hello`](doc/slop.txt) | Enable the example module and run its reusable lifecycle, keymap and event test. Disabled by default.<br>`:h slop-module-tests` |
| [<img src="media/previews/color.webp" alt="Watch Color preview hex, RGB and translucent colors as you type" width="220">](media/demos/color.mp4?raw=true) | **Color** · [0:10](media/demos/color.mp4?raw=true)<br>[`:h slop-color`](doc/slop-color.txt) | Type `#FFFFFF` for black text on white or `#123AFE` for white text on blue. Change the alpha in `rgba()` to see the contrast adjust.<br>`:Slop color toggle` |

The recordings use [Git LFS](https://git-lfs.com/). To download them in a local checkout, run `git lfs pull --include="media/demos/*.mp4"`. The plugin works without the videos.

Inline reviews put the proposed text in the live buffer. Resolve them before `:wa`: if you save a preview and later reject it, write the restored buffer again to update the file on disk.

REST now keeps separate cookie jars for each environment. Existing shared `cookies.txt` files are ignored, so log in again in each environment. Keep different accounts in separate environments. A chain can discover a cookie conflict after an earlier step has already run. See `:h slop-rest-chaining` for examples. Use `# @prompt-secret name` for sensitive values whose names don't identify them as credentials.

### Secrets in shell files

Cloak masks sensitive assignments such as `export SOME_KEY_KEY=some-value-value` in `.zshrc` and other shell files. It also masks multiline secrets. See `:h slop-cloak` for the supported patterns and limits. Masking protects the display and Slop's AI context. The buffer, file and ordinary yanks still contain the original value.

For long-lived credentials, prefer a password manager and fetch them only when needed. If you use a private shell file, keep it outside version control, restrict access to your account (`chmod 600`), and source it only if you trust its contents. `source` runs shell code. Avoid automatically sourcing a project's `.env` from `.zshrc`; exported values are inherited by child processes.

## Requirements

- Neovim 0.12+
- `curl` and `git`
- Optional: `rg` (ripgrep) for faster project searches in Ask
- For AI features: an API endpoint or an ACP agent on `$PATH`. You can also [turn AI off](#use-slop-without-ai).

## Install (lazy.nvim / LazyVim)

In LazyVim, create `~/.config/nvim/lua/plugins/slop.lua`. This is a complete plugin spec:

```lua
return {
  "hexdigest123/slop.nvim",
  lazy = false, -- Slop loads individual modules on demand
  main = "slop",
  opts = {
    ui = { picker = "builtin" },
    term = { layout = "split" }, -- "float", "split", or "vsplit"
    marks = { keymaps = { menu = "<leader>jm" } },
    commit = { auto = false }, -- generate only on request, once configured
  },
}
```

1. Run `:Lazy sync`, then restart Neovim. With standalone lazy.nvim, put the same spec in your plugin list.
2. Run `:Slop health`. **Shared AI provider: undefined** is expected. Put the cursor on a help link and press `Ctrl-]` to open it.
3. Try `:Slop term use tests` or `:Slop todo list`. Both work immediately. Use `:Slop modules` to inspect the rest.

Each key in `opts` configures one module or a shared setting. Remove the example keys to use the standard layout and shortcuts. Set a module to `false` to disable it, e.g. `todo = false`. Lazy calls `setup(opts)` for you. With `vim.pack`, pass that same `opts` table to `require("slop").setup(opts)`.

### Enable AI for just one module

For example, to try Ask with an Anthropic account, set `ANTHROPIC_API_KEY` in Neovim's environment and add this **inside `opts`** in the file above:

```lua
ask = {
  provider = "api",
  api = { service = "anthropic", model = "claude-sonnet-4-6" },
},
```

Restart Neovim and check the **ask** section of `:Slop health`. The shared provider stays undefined. Open a source file and run `:Slop ask preview Where is the entry point?` to inspect the context. Press `q` to cancel or `Enter` to send. Completion and commit generation stay idle.

To share that configuration across modules, change `ask = { ... }` to `ai = { ... }`. See [API and ACP examples](#choose-an-ai-provider) or [mix providers by module](#mix-providers-by-module).

### Use slop without AI

You can leave AI unconfigured and still use local actions such as `:Slop doc check` and `:Slop commit preview`. To remove the AI modules and their shortcuts entirely, set `ai = false` in `opts`:

```lua
return { "hexdigest123/slop.nvim", opts = { ai = false } }
```

`ai = { enabled = false }` does the same and lets you keep provider settings. Both disable Ask, Complete, Commit, Edit, Review, Doc and REST's AI actions. The HTTP client, terminal, project commands, marks, TODOs, cloak, color, context and LSP progress still work. `:Slop modules enable` cannot override the switch.

### Preview colors as you type

Color is on by default. It highlights the entire literal and chooses black or white text for readability. Try `#123AFE`, `rgb(52 211 153)`, `rgba(255, 255, 255, .5)` or `oklch(70% .15 210)`. Translucent colors blend with your editor background. Numeric values work offline. For names and custom tokens, Slop uses the colors your language server reports to Neovim. See the [full format list](doc/slop-color.txt).

Run `:Slop color toggle` to show or hide previews. To bind a key and skip specific filetypes, add this inside `opts`:

```lua
color = { keymaps = { toggle = "<leader>tc" }, exclude = { "gitcommit" } },
```

### Project shell commands

Run `:Slop command edit` to open `.nvim/commands.txt` in the current project. Save one command per line:

```text
git status --short
npm run build
npm test
@Test one :: npm test -- {{file}}
```

Press `<leader>!` or run `:Slop command` and type to search. Press **Enter** to put the selection on the command line, for example `:!npm test`. Review or edit it, then press **Enter** again to run it or **Esc** to cancel.

For the named `Test one` entry, enter a file when prompted. Slop quotes the answer as a shell argument and offers the same editable command line. Keep `{{file}}` outside shell quotes. Command arguments can appear in history, so avoid entering secrets.

Check `:pwd` before running a command. The list belongs to the project of the current buffer, and `:!` uses Neovim's working directory. Escape `\!`, `\%` and `\#` for literal characters: Neovim expands them to the previous shell command, current file and alternate file respectively.

### Choose an AI provider

Use **one** of these configurations for shared AI. All models and commands below are examples. An API key in your environment or an installed agent alone never activates AI.

**Anthropic API** — set `ANTHROPIC_API_KEY` in Neovim's environment. Here is a complete LazyVim file with automatic completion and automatic commit generation turned off:

```lua
return {
  "hexdigest123/slop.nvim",
  lazy = false,
  main = "slop",
  opts = {
    ai = {
      provider = "api",
      api = { service = "anthropic", model = "claude-sonnet-4-6" },
    },
    complete = false, -- remove this line for suggestions as you type
    commit = { auto = false },
  },
}
```

**OpenRouter API** — replace the `ai` block above. Set `OPENROUTER_API_KEY` and use a model ID available to your account.

```lua
ai = {
  provider = "api",
  api = { service = "openrouter", model = "anthropic/claude-sonnet-4.6" },
},
```

Slop fills in the endpoint and authentication headers for these services. `api_key = "WORK_API_KEY"` reads a different environment variable. You can also use a function that returns a key. Never paste the key itself into the config.

**ACP (Agent Client Protocol)** — install and sign in to the agent first. Replace the `ai` block in the LazyVim file with one of these commands. Each argument is a separate string.

```lua
-- OpenCode 2 (use "opencode" if that's your executable)
ai = { provider = "acp", acp = { "opencode2", "acp" } },

-- Or, for Mistral Vibe:
-- ai = { provider = "acp", acp = { "vibe-acp" } },
```

The agent handles model selection and authentication. Use `acp = { cmd = { "vibe-acp" }, init_timeout = 90000 }` for additional options. Configure the agent's own file and command permissions too: slop can only reject actions the agent asks about.

### Mix providers by module

`ask`, `edit`, `review`, `complete`, `commit`, `doc` and `rest` all accept the same `provider`, `api` and `acp` options. A module can select the other shared block or supply its own. For example, replace the entire `opts` table above to use OpenCode for most tasks, Anthropic for Doc, and a local Ollama model for completion (`ollama pull qwen2.5-coder:7b`):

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

Run `:Slop health` to check each module's provider, key variable or agent executable. If you use `ai.providers` or `ai.agents`, select each named entry explicitly. See `:h slop-ai` for examples.

### Switch providers

Give another setup a name under `ai.profiles`. Then switch all modules at once with **`<leader>am`** or `:Slop provider offline`, and go back with `:Slop provider default`:

```lua
ai = {
  provider = "api",
  api = { service = "anthropic", model = "claude-sonnet-4-6" },
  profiles = {
    offline = {
      api = {
        service = "ollama", model = "qwen2.5-coder:7b",
        url = "http://localhost:11434/v1/chat/completions", api_key = false,
      },
      complete = false, -- off while you use this profile
    },
  },
},
```

While you use a profile, no module sends anything to the provider it had before. A profile can also give single modules their own provider. See `:h slop-ai-profiles`.

`:Slop provider usage` shows the requests, tokens and costs of each module and model today, in the last seven days or this month. The counts stay on your computer and never contain any text.

### Ask about code

Press **`<leader>aq`**, type **Where is the implementation of the clock?** and press **Enter**. Or run `:SlopAsk Where is the implementation of the clock?`.

To ask about specific code, select it in Visual mode and press **`<leader>aq`**. You can also give either command a line range, for example `:10,20SlopAsk What does this do?` or `:10,20Slop ask`.

Ask searches the project and includes nearby code, Tree-sitter scope, diagnostics and LSP symbols when available. It sends one request per question and streams the answer into a Markdown split. ACP agents can use their own tools to inspect the project.

To inspect the local context first, use `:Slop ask preview Where is the implementation of the clock?`. Press **Enter** to recheck the context and send, or **q** to cancel. Without a project marker, API questions use only eligible source-buffer context; ACP needs a marked project.

A response might say “The clock starts in `src/clock.lua:42:5`.” Once the answer finishes, press **Enter** on that line to jump to line 42, column 5. Use `]r` / `[r` to move between references, `gq` to open them in quickfix, and `q` to close. `:Slop ask open` brings the answer back.

Press **`a`** in the answer split to ask a follow-up like **Who calls it?** After jumping to code or closing the split, use `:Slop ask followup Who calls it?` in the same project. Ask includes up to four previous exchanges. To start fresh, run `:SlopAsk` or press `<leader>aq` from a source buffer.

To learn how some code changed over time, select it and press **`<leader>ah`**. Ask explains how it differs from its first version, which commits changed it and why. Press **Enter** on a commit hash in the answer to see what that commit did to your lines. To check the request before it is sent, use `:10,20Slop! ask history`.

### Review code

Run `:Slop review` before you commit, or `:Slop review main` to check everything on your branch. What the AI finds becomes a comment on its line and an entry in the quickfix list.

You can also write comments yourself. Select some code, press **`<leader>ar`** and say what should change. Then press **`<leader>af`** on a comment, or run `:Slop review fix all`, and accept or reject each change in an inline diff. `]r` and `[r` move between comments. They last until you quit Neovim. See `:h slop-review`.

### Project skills

A skill is guidance that Edit and Ask send only when you name it. Put a folder or a Markdown file in your project's `.nvim/skills`:

```text
.nvim/skills/cloudflare/SKILL.md
.nvim/skills/cloudflare/references/d1.md
.nvim/skills/testing.md
```

Then mention its name: **how can we integrate cloudflare with this**. Slop adds everything in the `cloudflare` folder to the prompt and tells you so. See `:h slop-ai-skills`.

### Spend fewer tokens

An ACP agent can send far more text than slop's prompt: its own instructions, tools and MCP servers go out with every model call. Most providers cache that repeated text and charge less for it. See `:h slop-ai-tokens`, and `:h slop-complete-cost` for completion.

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
| `:Slop health`       | AI setup links and per-module checks (also `:checkhealth slop`)        |
| `:Slop modules`      | Which modules are enabled and loaded                                  |
| `:Slop log`          | slop's log (raise detail with `opts = { log = { level = "debug" } }`) |

Every keymap can be changed or turned off under the module's `keymaps` table, e.g.
`opts = { term = { keymaps = { toggle = "<C-\\>" } } }` or `toggle = false` (see `:h slop-keymaps`).
