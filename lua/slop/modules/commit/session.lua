--- commit: per-buffer generation flow (gather -> redact -> prompt -> ai.chat stream -> ghost text on the first empty
--- line of the message, which is line 1 in git's own layout).
local M = {}

local api = vim.api

---@class slop.commit.State
---@field buf integer
---@field kind "commit"|"unknown"      COMMIT_EDITMSG, or another gitcommit buffer (MERGE_MSG...: no auto)
---@field status "idle"|"gathering"|"streaming"|"done"|"accepted"|"partial"|"dismissed"|"stale"|"error"
---@field seq integer                  request generation (bumped on every request / cancel)
---@field variants string[][]
---@field index integer                variant shown (0 = none)
---@field attempt integer              requests made so far (temperature ramp)
---@field initial string[]             message when the buffer was attached (amend heuristic)
---@field cc? string                   comment character (nil until resolved, see with_comment_char)
---@field cc_waiting? fun()[]          run once `cc` is known
---@field handle? slop.http.Handle
---@field ctx? table                   gathered + redacted context, reused by regenerate
---@field generation? integer          secrets policy used to gather ctx
---@field restore? fun()               put back an untouched draft after an unsuccessful regeneration
---@field error? string
---@field explicit? boolean            the request was asked for (key, command): its failure is reported in full
---@field shown? string[]              the suggestion on screen, as given to show() (to place it again)
---@field shown_loading? boolean
---@field note? boolean                the status text on line 1 says why nothing came (until the buffer changes)

local states = {} ---@type table<integer, slop.commit.State>

local function log()
  return require("slop.core.log").scope("commit")
end

local function cfg()
  return require("slop.config").get("commit")
end

local function ghost()
  return require("slop.core.ui.ghost")
end

local function git()
  return require("slop.core.git")
end

local function util()
  return require("slop.core.util")
end

local function ns()
  return util().ns("commit")
end

local function resolve(buf)
  if buf == nil or buf == 0 then
    return api.nvim_get_current_buf()
  end
  return buf
end

---@param buf integer
---@param cc? string
---@param diff? boolean  also read the verbose diff below the scissors (only gather() wants it: it is the costly part)
---@return slop.git.CommitBuffer
local function parse(buf, cc, diff)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  return git().parse_commit_buffer(lines, { comment_char = cc, diff = diff == true })
end

--- Nothing was written yet: no message, or only the sign-off trailers git put there (`git commit -s`).
---@param p slop.git.CommitBuffer
---@return boolean
local function vacant(p)
  return p.empty or p.only_trailers
end

--- Where git runs for `buf`: its work tree, else the git dir it lies in (a bare repository whose commit is edited in
--- an Neovim that did not inherit GIT_DIR / GIT_WORK_TREE). Never the repository of the cwd for such a buffer.
---@param buf integer
---@return string? dir, string? root  root: the work tree, nil in a git dir
local function repo_dir(buf)
  local root = git().root(buf)
  if root then
    return root, root
  end
  return git().git_dir(buf), nil
end

-- gitcommit buffers that never hold a commit message: a tag annotation, notes, a branch description. The staged
-- diff has nothing to do with them.
local NOT_COMMIT = { TAG_EDITMSG = true, NOTES_EDITMSG = true, EDIT_DESCRIPTION = true }

---@param buf integer
---@return "commit"|"other"|"unknown"
local function message_kind(buf)
  local name = vim.fs.basename(api.nvim_buf_get_name(buf))
  if name == "COMMIT_EDITMSG" then
    return "commit"
  end
  return NOT_COMMIT[name] and "other" or "unknown"
end

-- core.commentChar = auto: git takes the first of these that starts no line of the message
local AUTO_CANDIDATES = "#;@!$%^&|:"

--- The comment character git picked for `auto`: the first one of the comment block it appends after the message,
--- else (no comment block, e.g. --no-status) the first candidate that starts no line.
---@param lines string[]
---@return string
local function auto_comment_char(lines)
  for i = #lines, 1, -1 do
    if lines[i]:find("%S") then
      local c = lines[i]:sub(1, 1)
      if AUTO_CANDIDATES:find(c, 1, true) then
        return c
      end
      break
    end
  end
  for c in AUTO_CANDIDATES:gmatch(".") do
    local used = false
    for _, l in ipairs(lines) do
      used = used or l:sub(1, 1) == c
    end
    if not used then
      return c
    end
  end
  return "#"
end

--- Run `fn` once the buffer's comment character is known: the scissors line's prefix, else git's
--- core.commentChar / core.commentString (`auto` read from the buffer). Nothing is decided with a guessed "#":
--- `;` comment lines would count as a message.
---@param st slop.commit.State
---@param fn fun()
local function with_comment_char(st, fn)
  if st.cc then
    return fn()
  end
  local asked = st.cc_waiting ~= nil
  st.cc_waiting = st.cc_waiting or {}
  table.insert(st.cc_waiting, fn)
  if asked then
    return
  end
  local function resolved(cc)
    st.cc = cc
    local waiting = st.cc_waiting or {}
    st.cc_waiting = nil
    for _, f in ipairs(waiting) do
      f()
    end
  end
  local parsed = parse(st.buf)
  if parsed.scissors then
    return resolved(parsed.comment_char)
  end
  local args = { "config", "--get-regexp", [[^core\.comment(char|string)$]] }
  git().run(args, { cwd = (repo_dir(st.buf)) }, function(res)
    if not util().buf_valid(st.buf) then
      return
    end
    local value
    for line in res.stdout:gmatch("[^\n]+") do
      value = line:match("^%S+ (.*)$") -- aliases of each other: the one git read last wins
    end
    if value == "auto" then
      value = auto_comment_char(api.nvim_buf_get_lines(st.buf, 0, -1, false))
    end
    resolved((value and value ~= "") and value or "#")
  end)
end

local function ghost_id(st)
  return ("slop.commit:%d:%d"):format(st.buf, st.seq)
end

--- Is the visible ghost in `buf` one of ours?
local function ours(buf)
  local g = ghost().get(buf)
  return g ~= nil and type(g.id) == "string" and vim.startswith(g.id, "slop.commit:"), g
end

---@param st slop.commit.State
---@param text? string  virtual text at the end of line 1 (nil: none)
---@param note? boolean  it is the outcome of a request, not its progress (see fail())
local function set_status(st, text, note)
  st.note = text ~= nil and note == true or nil
  if not util().buf_valid(st.buf) then
    return
  end
  api.nvim_buf_clear_namespace(st.buf, ns(), 0, -1)
  if text then
    pcall(api.nvim_buf_set_extmark, st.buf, ns(), 0, 0, {
      virt_text = { { text, "SlopCommitStatus" } },
      virt_text_pos = "eol",
      hl_mode = "combine",
      undo_restore = false,
    })
  end
end

local function cancel(st)
  st.seq = st.seq + 1
  if st.handle then
    local h = st.handle
    st.handle = nil
    pcall(function()
      h:cancel()
    end)
  end
end

local function clear_ghost(st)
  if util().buf_valid(st.buf) and ours(st.buf) then
    ghost().clear(st.buf)
  end
  st.shown = nil
  set_status(st, nil)
end

local function restore_draft(st)
  local restore = st.restore
  st.restore = nil
  if restore and util().buf_valid(st.buf) then
    clear_ghost(st)
    restore()
  end
end

--- The user typed a message (or the buffer went away): drop whatever is in flight / shown.
---@return boolean stale
local function check_stale(st)
  if not util().buf_valid(st.buf) then
    cancel(st)
    return true
  end
  if not st.cc or vacant(parse(st.buf, st.cc)) then
    return false -- (nothing runs before the comment character is known)
  end
  if st.status == "partial" then
    return true
  end
  if st.status == "gathering" or st.status == "streaming" or ours(st.buf) then
    st.restore = nil -- the user is writing a new message
    cancel(st)
    clear_ghost(st)
    st.status = "stale"
  end
  return true
end

--- Where a suggestion goes in `buf`, and how many line breaks have to follow it: on the first empty line of the
--- message area (line 1 in git's own layout, the line after a comment-only commit.template), else above line 1.
--- Above a comment or a trailer it must end with a line break of its own: glued to the comment, that line would
--- no longer start with the comment character and git would commit it as message text.
---@param buf integer
---@param cc string
---@return integer row, integer gap  row: 0-based
local function anchor(buf, cc)
  local p = parse(buf, cc)
  local trailer = p.trailers and p.trailers[1] or nil
  local blank = p.first_blank
  if blank then
    -- (an empty line below the first screen of a long template is no place to show something)
    local win = vim.fn.bufwinid(buf)
    if blank > (win ~= -1 and api.nvim_win_get_height(win) or 24) then
      blank = nil
    end
  end
  if blank then
    return blank - 1, trailer == blank + 1 and 1 or 0 -- (a trailer block starts after an empty line)
  end
  return 0, trailer == 1 and 2 or 1
end

---@param st slop.commit.State
---@param lines string[]
---@param loading boolean
---@param row? integer  where (default: anchor())
---@param gap? integer
local function show(st, lines, loading, row, gap)
  local buf = st.buf
  if not row then
    row, gap = anchor(buf, st.cc)
  end
  st.shown, st.shown_loading = lines, loading
  local text = vim.deepcopy(lines)
  for _ = 1, gap do
    text[#text + 1] = ""
  end
  local n = #st.variants
  ghost().show(buf, row, 0, text, {
    id = ghost_id(st),
    counter = (not loading and n > 1) and { st.index, n } or nil,
    loading = loading,
    on_accept = function(_, kind)
      st.restore = nil
      cancel(st)
      set_status(st, nil)
      if kind ~= "all" and ours(buf) then
        st.status = "partial" -- the remainder stays visible (ghost.accept_word() and the like)
        return
      end
      st.shown = nil
      st.status = "accepted"
      require("slop.core.events").emit("commit", "Accepted", { buf = buf, variant = st.index })
    end,
  })
end

--- The buffer changed under a visible suggestion and still has no message (the empty line it sat on was deleted,
--- a comment was typed in front of it): show it where it belongs now. Accepting inserts at the mark, wherever the
--- edit moved it.
---@param st slop.commit.State
local function reanchor(st)
  if not st.shown or st.status == "partial" then
    return
  end
  local mine, g = ours(st.buf)
  if not mine then
    return
  end
  local row, gap = anchor(st.buf, st.cc)
  if g.row ~= row or g.col ~= 0 or #g.lines ~= #st.shown + gap then
    show(st, st.shown, st.shown_loading == true, row, gap)
  end
end

--- A few words for the note fail() leaves in the buffer.
---@param err any
---@return string
local function reason(err)
  if type(err) ~= "table" then
    return "empty reply"
  end
  local msg = tostring(err.message or "")
  if err.kind == "config" then
    return (msg:find("is not set", 1, true) or msg:lower():find("api key", 1, true)) and "no API key" or "config"
  elseif err.kind == "http" and err.code then
    return "HTTP " .. tostring(err.code)
  elseif err.kind == "timeout" then
    return "timeout"
  elseif err.kind == "curl" or err.kind == "spawn" then
    return "network"
  end
  return "error"
end

local function fail(st, err)
  st.status = "error"
  st.handle = nil
  st.error = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
  set_status(st, nil)
  restore_draft(st)
  -- a partly streamed suggestion must not stay acceptable: back to the last complete variant, if there is one
  if util().buf_valid(st.buf) and ours(st.buf) then
    if st.variants[st.index] then
      show(st, st.variants[st.index], false)
    else
      ghost().clear(st.buf)
      st.shown = nil
    end
  end
  if st.explicit then
    log().warn("commit message generation failed: %s", st.error)
    return
  end
  -- Nobody asked for this request (the buffer just opened): the reason goes to the log, and a few words where the
  -- "generating…" text was say that nothing came. A message would wrap on a narrow screen: `git commit` would stop
  -- at a hit-enter prompt every time the request fails (no API key configured, no network).
  log().info("commit message generation failed: %s", st.error)
  set_status(st, ("slop: no suggestion (%s), see :Slop log"):format(reason(err)), true)
end

local function textwidth(buf)
  local tw = vim.bo[buf].textwidth
  return (tw and tw > 0) and tw or 72
end

-- Gathering --------------------------------------------------------------------------------------

local function read_conventions(root, c)
  if not c.conventions or c.conventions == "" then
    return nil
  end
  local project = require("slop.core.project")
  local path = project.file(c.conventions, { root = root })
  if not path then
    return nil
  end
  local secrets = require("slop.core.secrets")
  if secrets.is_blocked(path) then
    return nil
  end
  local text = project.read_file(path)
  return text and (secrets.redact_text(text, path)) or nil
end

--- Collect everything the prompt needs (async, in parallel) and redact it.
---@param st slop.commit.State
---@param parsed slop.git.CommitBuffer  with the verbose diff (parse(buf, cc, true))
---@param opts {amend?: boolean}
---@param cb fun(ctx: table?, err: string?)
local function gather(st, parsed, opts, cb)
  local g = git()
  local c = cfg()
  -- `root` is nil for a bare repository whose commit is edited without git's environment: git runs in the git dir
  -- then (the index and the history are there), and nothing that needs a work tree is tried
  local dir, root = repo_dir(st.buf)
  if not dir then
    cb(nil, "not inside a git repository")
    return
  end
  local raw = { comment_char = st.cc or parsed.comment_char }
  local pending = 1
  local function done()
    pending = pending - 1
    if pending > 0 then
      return
    end
    if not util().buf_valid(st.buf) then
      cb(nil, "the commit buffer was closed") -- (wiped while git ran; generate() drops the answer)
      return
    end
    if not raw.diff or vim.trim(raw.diff) == "" then
      cb(nil, raw.diff_err or "nothing to describe: no staged changes")
      return
    end
    local secrets = require("slop.core.secrets")
    local prompt = require("slop.modules.commit.prompt")
    local diff, unreadable = prompt.sanitize_diff(raw.diff)
    -- the diff's paths are relative to the repository: with its root, absolute / ~/ block globs apply too
    diff = secrets.redact_diff(diff, { root = root, markers = raw.markers })
    diff = prompt.redact_hunks(diff, root)
    local budgeted, files, cut = prompt.budget_diff(diff, { max_chars = c.max_diff_chars, summarize = c.summarize })
    if #files == 0 then
      -- every section had a header that cannot be read and was dropped: asked about an empty diff, the model
      -- would make a message up
      cb(
        nil,
        unreadable > 0 and "nothing to describe: the file headers of the diff cannot be read"
          or "nothing to describe: no staged changes"
      )
      return
    end
    local function red(list)
      return vim.tbl_map(function(s)
        return (secrets.redact_text(s))
      end, list or {})
    end
    local name = vim.fs.basename(dir)
    if not root and name:match("^.+%.git$") then
      name = name:sub(1, -5) -- "dotfiles.git"
    end
    cb({
      root = root,
      git_dir = not root and dir or nil,
      comment_char = raw.comment_char,
      source = raw.source,
      amend = raw.amend,
      repo = name,
      branch = raw.branch and (secrets.redact_text(raw.branch)) or nil,
      user_commits = red(raw.user_commits),
      repo_commits = red(raw.repo_commits),
      previous = raw.amend and #st.initial > 0 and red(st.initial) or nil,
      diff = budgeted,
      files = files,
      max_files_chars = math.floor(c.max_diff_chars / 6),
      cut = cut,
      conventions = root and read_conventions(root, c) or nil,
      instructions = secrets.redact_text(c.instructions),
      style = c.style,
      textwidth = textwidth(st.buf),
    })
  end
  local function task(fn)
    pending = pending + 1
    fn(done)
  end

  task(function(fin)
    local function collected(diff, source)
      raw.diff, raw.source = diff, source
      g.key_markers(diff, dir, function(markers)
        raw.markers = markers
        fin()
      end)
    end
    local function with_amend(amend)
      raw.amend = amend
      g.staged_diff({ cwd = dir, amend = amend }, function(diff, err)
        if diff and vim.trim(diff) ~= "" then
          return collected(diff, amend and "amend" or "index")
        end
        raw.diff_err = err
        -- Nvim is git's editor (git exports GIT_INDEX_FILE): that index is what gets committed, so an empty one
        -- means an empty commit (--allow-empty), not changes to describe from the work tree
        if not c.unstaged_fallback or amend or vim.env.GIT_INDEX_FILE or not root then
          fin()
          return
        end
        g.staged_diff({ cwd = root, worktree = true }, function(wdiff)
          if wdiff and vim.trim(wdiff) ~= "" then
            return collected(wdiff, "worktree")
          end
          fin()
        end)
      end)
    end
    --- slop's own `git diff` (--no-textconv, --no-ext-diff) of what gets committed.
    local function own()
      if opts.amend ~= nil then
        return with_amend(opts.amend)
      end
      local amend, known = g.parent_amend()
      if known then
        with_amend(amend) -- git's own command line (`git commit -c HEAD` reuses HEAD's message and amends nothing)
      elseif #st.initial > 0 then
        g.head_message({ cwd = dir }, function(msg)
          -- (read like the buffer was: a "#123" line of the message is a comment or not, depending on st.cc)
          local lines = msg and vim.split(msg, "\n", { plain = true })
          local prev = lines and g.parse_commit_buffer(lines, { comment_char = st.cc, diff = false }).message
          with_amend(prev ~= nil and #prev > 0 and vim.deep_equal(prev, st.initial))
        end)
      else
        with_amend(false)
      end
    end
    if not parsed.diff then
      if parsed.diff_error then
        log().debug("verbose diff ignored: %s", parsed.diff_error)
      end
      return own()
    end
    -- The verbose section is git's diff of exactly what gets committed (-a, pathspecs, --amend). But git runs the
    -- textconv filters for it, and where such a filter decrypts (the sops / ansible-vault recipe) the buffer holds
    -- clear text that slop's own diff never asks for.
    local paths = {}
    for _, f in ipairs(g.split_diff(parsed.diff)) do
      paths[#paths + 1] = f.path
      paths[#paths + 1] = f.old_path
    end
    g.uses_textconv(paths, { cwd = dir, bare = root == nil }, function(yes)
      if yes then
        log().debug("verbose diff ignored: a textconv diff filter applies to it")
        return own()
      end
      collected(parsed.diff, "verbose")
    end)
  end)

  if c.branch then
    task(function(fin)
      g.branch({ cwd = dir }, function(b)
        raw.branch = b
        fin()
      end)
    end)
  end

  if c.recent > 0 then
    task(function(fin)
      g.recent_commits({ cwd = dir, n = c.recent }, function(rc)
        raw.user_commits, raw.repo_commits = rc.user, rc.repo
        fin()
      end)
    end)
  end

  done()
end

-- Requests ---------------------------------------------------------------------------------------

local function request(st)
  local c = cfg()
  local ctx = st.ctx
  local prompt = require("slop.modules.commit.prompt")
  local seq = st.seq
  local attempt = st.attempt
  st.attempt = st.attempt + 1
  st.status = "streaming"
  local parse_opts = { comment_char = ctx.comment_char, partial = true }
  local shown = false
  local function on_chunk(_, so_far, acc)
    if seq ~= st.seq or check_stale(st) then
      return
    end
    local lines = prompt.parse_reply(so_far or acc, parse_opts)
    if #lines > 0 then
      if not shown then
        set_status(st, nil)
        shown = true
      end
      show(st, lines, true)
    end
  end
  local acc = ""
  local ok, handle = pcall(function()
    return require("slop.services.ai.backend").request("commit", c, {
      cwd = ctx.root or ctx.git_dir,
      buf = st.buf,
      messages = prompt.build(ctx),
      max_tokens = c.max_tokens,
      temperature = math.min(c.temperature * (1 + attempt), c.max_temperature),
      timeout = c.timeout,
      stream = c.stream,
      on_chunk = c.stream and function(delta, so_far)
        acc = acc .. (delta or "")
        util().main(function()
          on_chunk(delta, so_far, acc)
        end)
      end or nil,
      on_done = function(text, err)
        util().main(function()
          if seq ~= st.seq then
            return
          end
          st.handle = nil
          if err then
            if type(err) == "table" and err.kind == "cancelled" then
              st.status = "dismissed"
              clear_ghost(st)
              restore_draft(st)
              return
            end
            fail(st, err)
            return
          end
          if check_stale(st) then
            return
          end
          local lines = prompt.parse_reply(text or acc, {
            comment_char = ctx.comment_char,
            wrap = c.wrap,
            textwidth = ctx.textwidth,
          })
          if #lines == 0 then
            fail(st, "the model returned an empty message")
            return
          end
          st.restore = nil
          st.variants[#st.variants + 1] = lines
          st.index = #st.variants
          st.status = "done"
          set_status(st, nil)
          show(st, lines, false)
          require("slop.core.events").emit(
            "commit",
            "Generated",
            { buf = st.buf, variant = st.index, count = #st.variants }
          )
        end)
      end,
    })
  end)
  if not ok then
    fail(st, handle)
    return
  end
  if seq == st.seq and st.status == "streaming" then
    st.handle = handle
  end
end

-- Public -----------------------------------------------------------------------------------------

--- Start tracking a gitcommit buffer (idempotent). Auto-generates in COMMIT_EDITMSG when enabled and the message is
--- empty. Tag annotations, notes and branch descriptions are not tracked (nil).
---@param buf integer
---@param opts? {auto?: boolean}
---@return slop.commit.State?
function M.attach(buf, opts)
  opts = opts or {}
  buf = resolve(buf)
  -- FileType and reload callbacks are scheduled and may outlive the module that queued them.
  if not require("slop.core.registry").is_loaded("commit") then
    return nil
  end
  if states[buf] then
    return states[buf]
  end
  if not util().buf_valid(buf) or vim.bo[buf].buftype ~= "" or not vim.bo[buf].modifiable then
    return nil
  end
  local kind = message_kind(buf)
  if kind == "other" then
    return nil
  end
  ---@cast kind "commit"|"unknown"
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  ---@type slop.commit.State
  local st = { buf = buf, kind = kind, status = "idle", seq = 0, variants = {}, index = 0, attempt = 0, initial = {} }
  states[buf] = st
  local group = util().augroup("commit")
  local ids = {} ---@type integer[]
  local function forget()
    cancel(st)
    if states[buf] == st then
      states[buf] = nil
    end
    -- an unloaded buffer keeps its buffer-local autocmds (returning true would only drop the BufUnload one):
    -- loading it again attaches anew
    for _, id in ipairs(ids) do
      pcall(api.nvim_del_autocmd, id)
    end
  end
  ids[1] = api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group,
    buf = buf,
    desc = "slop: commit: discard stale suggestions",
    callback = function()
      if states[buf] ~= st then
        return
      end
      if st.note then
        set_status(st, nil) -- (read by now)
      end
      if not check_stale(st) then
        reanchor(st)
      end
    end,
  })
  ids[2] = api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = group,
    buf = buf,
    desc = "slop: commit: forget buffer",
    callback = forget,
  })
  ids[3] = api.nvim_create_autocmd("BufReadPost", {
    group = group,
    buf = buf,
    desc = "slop: commit: the file was read again, start over",
    callback = function()
      -- The loaded buffer got the file's new content (:checktime, 'autoread') without being unloaded: git wrote
      -- it for another commit. The variants and the gathered diff belong to the previous one.
      clear_ghost(st)
      forget()
      vim.schedule(function()
        if util().buf_valid(buf) and vim.bo[buf].filetype == "gitcommit" then
          M.attach(buf)
        end
      end)
    end,
  })
  with_comment_char(st, function()
    if states[buf] ~= st then
      return
    end
    st.initial = git().parse_commit_buffer(lines, { comment_char = st.cc, diff = false }).message
    if opts.auto ~= false and cfg().auto and kind == "commit" and vacant(parse(buf, st.cc)) then
      M.generate(buf)
    end
  end)
  return st
end

--- Generate a message for `buf` (gitcommit). A non-empty message is only replaced with `force`. `explicit`: somebody
--- asked for it (a key, a command), so what goes wrong is reported in full.
---@param buf? integer
---@param opts? {amend?: boolean, force?: boolean, fresh?: boolean, explicit?: boolean}
---@return boolean started
function M.generate(buf, opts)
  opts = opts or {}
  buf = resolve(buf)
  local function say(msg)
    if opts.explicit then
      log().notify(msg, vim.log.levels.WARN)
    else
      log().info("%s", msg)
    end
  end
  if not util().buf_valid(buf) or vim.bo[buf].filetype ~= "gitcommit" then
    log().notify("not a git commit message buffer", vim.log.levels.WARN)
    return false
  end
  if message_kind(buf) == "other" then
    log().notify(
      ("%s is not a commit message (tag, notes or branch description)"):format(
        vim.fs.basename(api.nvim_buf_get_name(buf))
      ),
      vim.log.levels.WARN
    )
    return false
  end
  local st = states[buf] or M.attach(buf, { auto = false })
  if not st then
    log().notify("this commit buffer is not modifiable", vim.log.levels.WARN)
    return false
  end
  if not st.cc then
    -- what counts as the message depends on the comment character: go on once git answered
    with_comment_char(st, function()
      if states[buf] == st then
        M.generate(buf, opts)
      end
    end)
    return true
  end
  local parsed = parse(buf, st.cc, true)
  if not vacant(parsed) then
    if not opts.force then
      say("the commit message is not empty (regenerate or :Slop commit! replaces it)")
      return false
    end
    -- drop the message (one undo step): the lines above the scissors that are not comments. git's comment block,
    -- the scissors section and the sign-off trailers that close the message (`git commit -s`) stay as they are.
    cancel(st)
    clear_ghost(st)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local last = parsed.scissors and parsed.scissors - 1 or #lines
    local trailers = parsed.trailers or { 0, -1 }
    local keep = { "" }
    for i = 1, last do
      if vim.startswith(lines[i], parsed.comment_char) then
        keep[#keep + 1] = lines[i]
      elseif i >= trailers[1] and i <= trailers[2] then
        if i == trailers[1] then
          keep[#keep + 1] = "" -- (trailers follow an empty line)
        end
        keep[#keep + 1] = lines[i]
      end
    end
    local modified = vim.bo[buf].modified
    api.nvim_buf_set_lines(buf, 0, last, false, keep)
    local tick = api.nvim_buf_get_changedtick(buf)
    local removed = vim.list_slice(lines, 1, last)
    st.restore = function()
      if api.nvim_buf_get_changedtick(buf) ~= tick or not vim.bo[buf].modifiable then
        return -- edited since: the user is at it
      end
      api.nvim_buf_call(buf, function()
        pcall(vim.cmd, "undojoin") -- with the removal: one undo step that changes nothing
        api.nvim_buf_set_lines(buf, 0, #keep, false, removed)
        if not modified then
          vim.bo[buf].modified = false
        end
      end)
    end
    parsed = parse(buf, st.cc, true)
  end
  cancel(st)
  clear_ghost(st)
  local seq = st.seq
  st.error = nil
  st.explicit = opts.explicit == true
  local label = #st.variants > 0 and ("slop: generating variant %d…"):format(#st.variants + 1)
    or "slop: generating commit message…"
  set_status(st, label)
  local secrets = require("slop.core.secrets")
  if st.ctx and st.generation == secrets.generation() and not opts.fresh and opts.amend == nil then
    request(st)
    return true
  end
  st.status = "gathering"
  gather(st, parsed, opts, function(ctx, err)
    if seq ~= st.seq or not util().buf_valid(buf) then
      return
    end
    if err then
      st.status = "idle"
      set_status(st, nil)
      restore_draft(st)
      say(err)
      return
    end
    st.ctx = ctx
    st.generation = secrets.generation()
    if check_stale(st) then
      return
    end
    request(st)
  end)
  return true
end

--- Ask for a new variant (replaces a typed message; one undo step).
---@param buf? integer
---@return boolean
function M.regenerate(buf)
  return M.generate(buf, { force = true, explicit = true })
end

--- The state of `buf` when its commit suggestion is visible, after the text typed since the last TextChanged* was
--- looked at: Vim fires those only when no key is pending (fast typing, mappings, macros), and a message typed right
--- before the accept key would get the suggestion glued to it (or be dropped by next's regeneration).
---@param buf integer
---@return slop.commit.State?
local function shown(buf)
  local st = states[buf]
  if st and not check_stale(st) then
    reanchor(st) -- (the same goes for an edit that left the message empty: `dd` on line 1, then the accept key)
  end
  if not st or not ours(buf) then
    return nil
  end
  return st
end

--- Is a request on its way for `buf`? While nothing of it is on screen yet, next / prev wait for it instead of
--- falling through: pressed again before the first token, <C-n> would run keyword completion in Insert mode, and
--- the word it inserts cancels the request.
---@param buf integer
---@return boolean
local function pending(buf)
  local st = states[buf]
  return st ~= nil and (st.status == "gathering" or st.status == "streaming")
end

---@param buf? integer
---@return boolean accepted  false when no commit suggestion is visible (keymaps fall through)
function M.accept(buf)
  buf = resolve(buf)
  local st = shown(buf)
  if not st then
    return false
  end
  if st.status == "streaming" then
    cancel(st) -- accept what is visible now
    set_status(st, nil)
  end
  return ghost().accept(buf)
end

---@param buf? integer
---@return boolean
function M.dismiss(buf)
  buf = resolve(buf)
  local st = states[buf]
  if not st then
    return false
  end
  if not pending(buf) and not ours(buf) then
    return false
  end
  cancel(st)
  clear_ghost(st)
  restore_draft(st)
  st.status = "dismissed"
  return true
end

---@param buf? integer
---@return boolean
function M.next(buf)
  buf = resolve(buf)
  local st = shown(buf)
  if not st then
    return pending(buf)
  end
  if st.status == "streaming" then
    return true
  end
  if st.index < #st.variants then
    st.index = st.index + 1
    show(st, st.variants[st.index], false)
    return true
  end
  return M.generate(buf, { force = true, explicit = true })
end

---@param buf? integer
---@return boolean
function M.prev(buf)
  buf = resolve(buf)
  local st = shown(buf)
  if not st then
    return pending(buf)
  end
  if st.status == "streaming" or #st.variants < 2 then
    return true
  end
  st.index = st.index > 1 and st.index - 1 or #st.variants
  show(st, st.variants[st.index], false)
  return true
end

---@param buf? integer
---@return boolean
function M.is_visible(buf)
  return (ours(resolve(buf)))
end

---@param buf? integer
---@return {status: string, variants: string[][], index: integer, attempt: integer, error?: string, source?: string, amend?: boolean}?
function M.state(buf)
  local st = states[resolve(buf)]
  if not st then
    return nil
  end
  return {
    status = st.status,
    variants = vim.deepcopy(st.variants),
    index = st.index,
    attempt = st.attempt,
    error = st.error,
    source = st.ctx and st.ctx.source or nil,
    amend = st.ctx and st.ctx.amend or nil,
  }
end

--- Last built prompt context of `buf` (for tests / debugging).
---@param buf? integer
---@return table?
function M.context(buf)
  local st = states[resolve(buf)]
  return st and st.ctx and vim.deepcopy(st.ctx) or nil
end

--- Forget every buffer (teardown).
function M.reset()
  for _, st in pairs(states) do
    cancel(st)
    clear_ghost(st)
    restore_draft(st)
  end
  states = {}
end

return M
