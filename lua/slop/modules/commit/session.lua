--- commit: per-buffer generation flow (gather -> redact -> prompt -> ai.chat stream -> ghost text on the first empty
--- line of the message, which is line 1 in git's own layout).
local M = {}

local api = vim.api

---@class slop.commit.Draft
---@field tick integer
---@field modified boolean
---@field lines string[]       original lines above the scissors
---@field cleared string[]     those lines after removal
---@field remaining string[]   message text left by removal (e.g. mixed trailers)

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
---@field draft? slop.commit.Draft  saved until acceptance or a new message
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
---@param diff? boolean  read the verbose diff below the scissors for a local comparison
---@return slop.git.CommitBuffer
local function parse(buf, cc, diff)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  return git().parse_commit_buffer(lines, { comment_char = cc, diff = diff == true })
end

-- After an edit, clearing everything (ggdG to abort a commit) also removes Git's comments and
-- scissors. Distinguish that from an untouched blank placeholder left by regeneration itself.
local function empty_after_edit(p)
  return p.only_trailers or (p.empty and (p.first_comment ~= nil or p.scissors ~= nil))
end

local function matches_after_edit(draft, p)
  if p.empty or p.only_trailers then
    return empty_after_edit(p)
  end
  if vim.deep_equal(p.message, draft.remaining) then
    return true
  end
  -- Allow corrected values in the retained trailer paragraph and changes to sign-offs.
  -- A new "fix: ..." line is a message even though it has the shape of a trailer.
  if #draft.remaining == 0 or vim.tbl_contains(p.message, "") then
    return false
  end
  local function fields(lines)
    local keys, signed = {}, false
    for _, line in ipairs(lines) do
      if git().parse_commit_buffer({ line }, { comment_char = p.comment_char, diff = false }).only_trailers then
        signed = true
      else
        -- Compare the field order and indentation of folded values, preserving edits to their text.
        keys[#keys + 1] = line:match("^([%w%-]+:)%s*%S") or line:match("^%s+") or line
      end
    end
    return keys, signed
  end
  local keys, signed = fields(p.message)
  return signed and vim.deep_equal(keys, (fields(draft.remaining)))
end

--- Nothing was written yet: no message, or only the sign-off trailers git put there (`git commit -s`).
---@param st slop.commit.State
---@param p slop.git.CommitBuffer
---@return boolean
local function vacant(st, p)
  -- The diff and comments can change independently of the message. A mixed trailer paragraph
  -- left by forced generation is vacant only while the message still matches what we left.
  if st.draft then
    return api.nvim_buf_get_changedtick(st.buf) == st.draft.tick or matches_after_edit(st.draft, p)
  end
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
      return resolved("#") -- release waiters; each verifies it still owns the buffer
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
  local buf, draft = st.buf, st.draft
  st.draft = nil
  if not draft or not util().buf_valid(buf) then
    return
  end
  local unchanged = api.nvim_buf_get_changedtick(buf) == draft.tick
  local count, lines = #draft.cleared, draft.lines
  if not unchanged then
    -- A BufWritePre hook (e.g. EditorConfig) can trim the verbose diff before we run. Check the
    -- whole message, including any text appended below the old prefix, before restoring anything.
    local p = parse(buf, st.cc)
    if not matches_after_edit(draft, p) then
      return
    end
    local current = api.nvim_buf_get_lines(buf, 0, math.max(count, p.trailers and p.trailers[1] or 0), false)
    if not vim.deep_equal(current, draft.cleared) then
      -- Comments or spacing in the cleared area changed too. Keep them and the trailers in place;
      -- only put back the missing subject and body, replacing at most the initial empty line.
      local old = git().parse_commit_buffer(lines, { comment_char = st.cc, diff = false })
      if #old.message == #draft.remaining then
        return
      end
      local body = {}
      for i = 1, old.trailers and old.trailers[1] - 1 or #lines do
        if not vim.startswith(lines[i], st.cc) then
          body[#body + 1] = lines[i]
        end
      end
      count = current[1] == "" and 1 or 0
      if body[#body] == "" and current[count + 1] == "" then
        table.remove(body)
      elseif p.trailers and body[#body] ~= "" and current[count + 1] ~= "" then
        body[#body + 1] = "" -- a sign-off may have been added to a draft without trailers
      end
      lines = body
    end
  end
  clear_ghost(st)
  api.nvim_buf_call(buf, function()
    local modifiable = vim.bo[buf].modifiable
    if not modifiable then
      vim.bo[buf].modifiable = true -- it was modifiable when we cleared this draft
    end
    if unchanged then
      pcall(vim.cmd, "undojoin") -- only join our removal, never somebody else's edit
    end
    api.nvim_buf_set_lines(buf, 0, count, false, lines)
    if not modifiable then
      vim.bo[buf].modifiable = false
    end
    if unchanged and not draft.modified then
      vim.bo[buf].modified = false
    end
  end)
end

--- The user typed a message (or the buffer went away): drop whatever is in flight / shown.
---@return boolean stale
local function check_stale(st)
  if not util().buf_valid(st.buf) then
    cancel(st)
    return true
  end
  if not st.cc or vacant(st, parse(st.buf, st.cc)) then
    return false -- (nothing runs before the comment character is known)
  end
  if st.status == "partial" then
    return true
  end
  if st.status == "gathering" or st.status == "streaming" or ours(st.buf) then
    st.draft = nil -- the user is writing a new message
    cancel(st)
    clear_ghost(st)
    st.status = "stale"
  end
  return true
end

-- Parse the final paragraph together with the trailers Git already put in the buffer.
-- A generated "Refs: ..." belongs with an existing sign-off; a "fix: ..." subject doesn't.
local function reply_trailers(lines, kept, cc)
  if #kept == 0 or #lines == 0 then
    return
  end
  local opts = { comment_char = cc, diff = false }
  if not vim.tbl_contains(lines, "") then
    -- A mixed block at the top wouldn't be recognised as trailers. Still check
    -- for a reply consisting entirely of an echo or just sign-offs.
    if vim.deep_equal(lines, kept) or git().parse_commit_buffer(lines, opts).only_trailers then
      return 1
    end
    return
  end
  local combined = vim.list_extend(vim.list_slice(lines), kept)
  local block = git().parse_commit_buffer(combined, opts).trailers
  if block and block[1] <= #lines then
    return block[1]
  end
end

--- Where a suggestion goes in `buf`, and how many line breaks have to follow it: on the first empty line of the
--- message area (line 1 in git's own layout, the line after a comment-only commit.template), else above line 1.
--- Above a comment or a trailer it must end with a line break of its own: glued to the comment, that line would
--- no longer start with the comment character and git would commit it as message text.
---@param buf integer
---@param cc string
---@param lines string[]
---@return integer row, integer gap  row: 0-based
local function anchor(buf, cc, lines)
  local p = parse(buf, cc)
  local trailer = p.trailers and p.trailers[1] or nil
  local join = reply_trailers(lines, p.message, cc)
  if not p.empty and not trailer then
    -- Removing all leading blanks makes a mixed trailer paragraph look like a subject.
    -- vacant() already checked that only the retained paragraph remains.
    return 0, join and 1 or 2
  end
  if trailer and join then
    -- Git only reads the last paragraph as trailers. Insert next to the retained ones.
    if trailer > 1 and api.nvim_buf_get_lines(buf, trailer - 2, trailer - 1, false)[1] == "" then
      return trailer - 2, 0
    end
    return trailer - 1, 1
  end
  local blank = p.first_blank
  if blank then
    -- (an empty line below the first screen of a long template is no place to show something)
    local win = vim.fn.bufwinid(buf)
    if blank > (win ~= -1 and api.nvim_win_get_height(win) or 24) then
      blank = nil
    end
  end
  local row, gap = blank and blank - 1 or 0, blank and 0 or 1
  if trailer then
    -- Git strips intervening comments. Only a remaining blank line separates the trailer paragraph.
    for _, line in ipairs(api.nvim_buf_get_lines(buf, blank or 0, trailer - 1, false)) do
      if not line:find("%S") then
        return row, gap
      end
    end
    gap = gap + 1
  end
  return row, gap
end

---@param st slop.commit.State
---@param lines string[]
---@param loading boolean
---@param row? integer  where (default: anchor())
---@param gap? integer
local function show(st, lines, loading, row, gap)
  local buf = st.buf
  if not row then
    row, gap = anchor(buf, st.cc, lines)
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
      st.draft = nil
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
  local row, gap = anchor(st.buf, st.cc, st.shown)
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
  elseif err.kind == "truncated" then
    return "incomplete reply"
  elseif err.kind == "curl" or err.kind == "spawn" then
    return "network"
  end
  return "error"
end

local function fail(st, err)
  st.status = "error"
  st.handle = nil
  st.error = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
  restore_draft(st)
  -- Failure can precede the first chunk, or occur with streaming off. Discard any partial answer and
  -- show the last complete variant only where it still belongs (never over a draft or another ghost).
  clear_ghost(st)
  if st.variants[st.index] and not check_stale(st) and not ghost().is_visible(st.buf) then
    show(st, st.variants[st.index], false)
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
  local secrets = require("slop.core.secrets")
  local parts = {}
  local function add(path)
    if path and not secrets.is_blocked(path) then
      local text = project.read_file(path)
      if text then
        text = vim.trim(secrets.redact_text(text, path))
        if text ~= "" and text ~= parts[1] then
          parts[#parts + 1] = text
        end
      end
    end
  end
  add(project.global_file(c.conventions))
  if root then
    add(project.file(c.conventions, { root = root }))
  end
  return #parts > 0 and table.concat(parts, "\n\n") or nil
end

--- Collect everything the prompt needs (async, in parallel) and redact it.
---@param st {buf: integer, initial: string[], cc?: string}
---@param parsed slop.git.CommitBuffer  with the verbose diff (parse(buf, cc, true))
---@param opts {amend?: boolean, staged_only?: boolean}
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
  local name = api.nvim_buf_get_name(st.buf)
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
    if cfg() ~= c or api.nvim_buf_get_name(st.buf) ~= name or repo_dir(st.buf) ~= dir then
      cb(nil, "the configuration or repository changed; try again")
      return
    end
    if not raw.diff or vim.trim(raw.diff) == "" then
      cb(nil, raw.diff_err or "nothing to describe: no staged changes")
      return
    end
    local secrets = require("slop.core.secrets")
    local patch = require("slop.core.patch")
    -- the diff's paths are relative to the repository: with its root, absolute / ~/ block globs apply too
    local diff, unreadable = patch.redact(raw.diff, { root = root, markers = raw.markers })
    local budgeted, files, cut = patch.budget(diff, { max_chars = c.max_diff_chars, summarize = c.summarize })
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
    local repo = vim.fs.basename(dir)
    if not root and repo:match("^.+%.git$") then
      repo = repo:sub(1, -5) -- "dotfiles.git"
    end
    cb({
      root = root,
      git_dir = not root and dir or nil,
      comment_char = raw.comment_char,
      source = raw.source,
      amend = raw.amend,
      repo = secrets.redact_text(repo),
      branch = raw.branch and (secrets.redact_text(raw.branch)) or nil,
      user_commits = secrets.redact_lines(nil, raw.user_commits or {}),
      repo_commits = secrets.redact_lines(nil, raw.repo_commits or {}),
      previous = raw.amend and #st.initial > 0 and secrets.redact_lines(st.buf, st.initial) or nil,
      diff = budgeted,
      files = files,
      max_diff_chars = c.max_diff_chars,
      max_files_chars = math.floor(c.max_diff_chars / 6),
      cut = cut,
      conventions = read_conventions(root, c),
      instructions = secrets.redact_text(c.instructions),
      style = c.style,
      textwidth = vim.bo[st.buf].filetype == "gitcommit" and textwidth(st.buf) or 72,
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
    local parent_amend, known = g.parent_amend()
    local index = vim.env.GIT_INDEX_FILE or g.commit_index(dir)
    -- Pin an identified lock: if it disappears, the ordinary index may describe a different commit.
    local env = index and { GIT_INDEX_FILE = index } or nil
    local function describe(diff, err)
      if diff and vim.trim(diff) ~= "" then
        return collected(diff, raw.amend and "amend" or "index")
      end
      raw.diff_err = err
      local may_use_worktree = c.unstaged_fallback and root and not opts.staged_only
      if not may_use_worktree or err or raw.amend or known or index or parsed.scissors then
        return fin()
      end
      g.staged_diff({ cwd = root, worktree = true }, function(wdiff)
        if wdiff and vim.trim(wdiff) ~= "" then
          return collected(wdiff, "worktree")
        end
        fin()
      end)
    end
    local function with_amend(amend)
      raw.amend = amend
      -- Only our own fixed-prefix, no-textconv diff supplies content. A detached editor cannot
      -- recover Git's command-line prefix overrides, and a hook may have changed the index.
      g.staged_diff({ cwd = dir, amend = amend, env = env }, function(diff, err)
        if not err and amend and not known and opts.amend == nil and parsed.diff and parsed.diff ~= diff then
          -- `-c HEAD` also pre-fills HEAD's message. An exact match to the ordinary staged diff
          -- but not the amend diff can disambiguate it without ever sending the buffer snapshot.
          return g.staged_diff({ cwd = dir, env = env }, function(staged, staged_err)
            if staged_err then
              return describe(nil, staged_err)
            end
            if staged == parsed.diff then
              raw.amend = false
              return describe(staged)
            end
            describe(diff, err)
          end)
        end
        describe(diff, err)
      end)
    end
    if opts.amend ~= nil then
      with_amend(opts.amend)
    elseif known then
      with_amend(parent_amend) -- `git commit -c HEAD` reuses HEAD's message and amends nothing
    elseif #st.initial > 0 then
      g.head_message({ cwd = dir }, function(msg)
        local lines = msg and vim.split(msg, "\n", { plain = true })
        local prev = lines and g.parse_commit_buffer(lines, { comment_char = st.cc, diff = false }).message
        with_amend(prev ~= nil and #prev > 0 and vim.deep_equal(prev, st.initial))
      end)
    else
      with_amend(false)
    end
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

--- Preview and generation must make the same choice between reusing a variant's context and gathering anew.
local function cached(st, opts)
  if opts.fresh or opts.amend ~= nil or not st.ctx then
    return nil
  end
  local same_policy = st.generation == require("slop.core.secrets").generation()
  if same_policy and repo_dir(st.buf) == (st.ctx.root or st.ctx.git_dir) then
    return st.ctx
  end
end

-- Requests ---------------------------------------------------------------------------------------

-- Keep a folded trailer together when matching an echoed entry from an amended message.
local function trailer_entries(lines, first)
  local entries = {}
  for i = first, #lines do
    if i > first and lines[i]:match("^%s") then
      entries[#entries] = entries[#entries] .. "\n" .. lines[i]
    else
      entries[#entries + 1] = lines[i]
    end
  end
  return entries
end

local function without_echoed_trailers(st, lines)
  local kept = parse(st.buf, st.cc).message
  local first = reply_trailers(lines, kept, st.cc)
  if not first then
    return lines
  end
  local existing = trailer_entries(kept, 1)
  local out = vim.list_slice(lines, 1, first - 1)
  for _, entry in ipairs(trailer_entries(lines, first)) do
    if not vim.tbl_contains(existing, entry) then
      vim.list_extend(out, vim.split(entry, "\n", { plain = true }))
    end
  end
  if out[#out] == "" then
    table.remove(out)
  end
  return out
end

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
  local function streaming()
    return seq == st.seq and st.status == "streaming"
  end
  local function on_chunk(_, so_far, acc)
    if not streaming() or check_stale(st) then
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
      is_cancelled = function()
        return seq ~= st.seq
      end,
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
          if not streaming() then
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
          lines = without_echoed_trailers(st, lines)
          if #lines == 0 then
            fail(st, "the model returned an empty message")
            return
          end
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
  if streaming() then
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
  -- The FileType hook must stay quiet and avoid reading the index on a
  -- fresh install. A local preview can still attach with auto = false.
  if opts.auto ~= false and not require("slop.services.ai.backend").resolve("commit", cfg()).provider then
    return nil
  end
  if not util().buf_valid(buf) or vim.bo[buf].filetype ~= "gitcommit" then
    return nil
  end
  if vim.bo[buf].buftype ~= "" or not vim.bo[buf].modifiable then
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
    buffer = buf,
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
    buffer = buf,
    desc = "slop: commit: forget buffer",
    callback = forget,
  })
  ids[3] = api.nvim_create_autocmd("BufReadPost", {
    group = group,
    buffer = buf,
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
  ids[4] = api.nvim_create_autocmd("BufWritePre", {
    group = group,
    buffer = buf,
    desc = "slop: commit: save the draft until its replacement is accepted",
    callback = function()
      if states[buf] == st and (st.draft or not st.cc) then
        M.dismiss(buf)
      end
    end,
  })
  ids[5] = api.nvim_create_autocmd({ "BufFilePost", "FileType" }, {
    group = group,
    buffer = buf,
    desc = "slop: commit: stop tracking a buffer that is no longer a commit message",
    callback = function()
      if vim.bo[buf].filetype ~= "gitcommit" or message_kind(buf) == "other" then
        forget()
        clear_ghost(st)
        restore_draft(st)
      end
    end,
  })
  -- The initial Git lookup is part of automatic generation: dismissal or writing the
  -- buffer while it runs must also prevent the subsequent provider request.
  if opts.auto ~= false and cfg().auto and kind == "commit" then
    st.status = "gathering"
  end
  with_comment_char(st, function()
    if states[buf] ~= st then
      return
    end
    st.initial = git().parse_commit_buffer(lines, { comment_char = st.cc, diff = false }).message
    if st.seq == 0 and st.status == "gathering" then
      st.status = "idle"
      if cfg().auto and vacant(st, parse(buf, st.cc)) then
        -- An external editor can't distinguish --allow-empty from a manually opened empty buffer.
        M.generate(buf, { staged_only = true })
      end
    end
  end)
  return st
end

local preview_seq = 0

--- Build locally, without starting a request or replacing a draft, suggestion or cached context.
---@param buf? integer
---@param opts? slop.commit.PreviewOpts
---@return boolean started
function M.preview(buf, opts)
  opts = opts or {}
  buf = resolve(buf)
  local win, origin = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if not opts.on_done then
    preview_seq = preview_seq + 1
  end
  local seq = preview_seq
  local function finish(ctx, err)
    local moved = api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= origin
    if not opts.on_done and (seq ~= preview_seq or moved) then
      return -- the user left or started a newer preview
    end
    local preview = require("slop.modules.commit.preview")
    local result = ctx and preview.build(ctx) or nil
    if opts.on_done then
      opts.on_done(result, err)
    elseif result then
      preview.open(result)
    else
      log().notify(err, vim.log.levels.WARN)
    end
  end
  if not util().buf_valid(buf) or vim.bo[buf].buftype ~= "" or message_kind(buf) == "other" then
    finish(nil, "preview needs a commit message or a repository file")
    return false
  end
  if vim.bo[buf].filetype ~= "gitcommit" then
    -- A source buffer supplies the repository only. Never parse its text as a message or verbose diff.
    if api.nvim_buf_get_name(buf) == "" or not git().git_dir(buf) then
      finish(nil, "not inside a git repository")
      return false
    end
    local source = { buf = buf, initial = {}, cc = "#" }
    gather(source, git().parse_commit_buffer({}), { amend = opts.amend == true, staged_only = true }, finish)
    return true
  end
  local st = states[buf] or M.attach(buf, { auto = false })
  if not st then
    finish(nil, "this commit buffer is not modifiable")
    return false
  end
  if not st.cc and st.seq == 0 then
    cancel(st) -- the initial comment-character lookup must not trigger automatic generation
    st.status = "idle"
  end
  with_comment_char(st, function()
    if states[buf] ~= st then
      return finish(nil, "the commit buffer changed")
    end
    local ctx = cached(st, opts)
    if ctx then
      return finish(ctx)
    end
    gather(st, parse(buf, st.cc, #st.initial > 0), opts, function(result, err)
      if states[buf] ~= st then
        return finish(nil, "the commit buffer changed")
      end
      finish(result, err)
    end)
  end)
  return true
end

--- Generate a message for `buf` (gitcommit). A non-empty message is only replaced with `force`. `explicit`: somebody
--- asked for it (a key, a command), so what goes wrong is reported in full.
---@param buf? integer
---@param opts? {amend?: boolean, force?: boolean, fresh?: boolean, explicit?: boolean, staged_only?: boolean}
---@return boolean started
function M.generate(buf, opts)
  opts = opts or {}
  buf = resolve(buf)
  local backend = require("slop.services.ai.backend")
  if not backend.resolve("commit", cfg()).provider then
    if opts.explicit then
      log().notify(backend.missing, vim.log.levels.WARN)
    end
    return false
  end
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
  if not st or not vim.bo[buf].modifiable then
    log().notify("this commit buffer is not modifiable", vim.log.levels.WARN)
    return false
  end
  if not st.cc then
    -- what counts as the message depends on the comment character: go on once git answered
    cancel(st)
    local seq, tick = st.seq, api.nvim_buf_get_changedtick(buf)
    st.status = "gathering"
    with_comment_char(st, function()
      if states[buf] == st and st.seq == seq then
        st.status = "idle"
        if api.nvim_buf_get_changedtick(buf) == tick or empty_after_edit(parse(buf, st.cc)) then
          M.generate(buf, opts)
        end
      end
    end)
    return true
  end
  local parsed = parse(buf, st.cc, #st.initial > 0)
  if not vacant(st, parsed) then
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
    st.draft = {
      tick = api.nvim_buf_get_changedtick(buf),
      lines = vim.list_slice(lines, 1, last),
      cleared = keep,
      remaining = git().parse_commit_buffer(keep, { comment_char = st.cc, diff = false }).message,
      modified = modified,
    }
  end
  cancel(st)
  clear_ghost(st)
  local seq = st.seq
  st.error = nil
  st.explicit = opts.explicit == true
  local label = #st.variants > 0 and ("slop: generating variant %d…"):format(#st.variants + 1)
    or "slop: generating commit message…"
  set_status(st, label)
  if cached(st, opts) then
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
    st.generation = require("slop.core.secrets").generation()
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
---@return boolean accepted  false until a complete suggestion is visible
function M.accept(buf)
  buf = resolve(buf)
  local st = shown(buf)
  if not st or st.status == "streaming" or not vim.bo[buf].modifiable then
    -- The final stop reason can still say the provider cut the message off.
    return false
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
  if not pending(buf) and not st.draft and not ours(buf) then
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
  preview_seq = preview_seq + 1
  for _, st in pairs(states) do
    cancel(st)
    clear_ghost(st)
    restore_draft(st)
  end
  states = {}
end

return M
