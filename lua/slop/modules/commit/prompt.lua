--- commit: prompt building and reply parsing (pure, no buffer/process access).
---
--- The system rules and the tag layout of the user message are adapted from Microsoft's VS Code Copilot Chat
--- extension, src/extension/prompts/node/git/gitCommitMessagePrompt.tsx (microsoft/vscode-copilot-chat):
---
---   Copyright (c) Microsoft Corporation. All rights reserved.
---   MIT License
---
---   Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
---   documentation files (the "Software"), to deal in the Software without restriction, including without limitation
---   the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and
---   to permit persons to whom the Software is furnished to do so, subject to the following conditions:
---
---   The above copyright notice and this permission notice shall be included in all copies or substantial portions
---   of the Software.
---
---   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO
---   THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
---   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
---   CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
---   IN THE SOFTWARE.
---
--- Changes: the ORIGINAL CODE block is not sent (too expensive), so step 2 is dropped; a changed-files summary,
--- the message of an amended commit and slop's style hints were added; typos fixed.
local M = {}

M.SYSTEM = table.concat({
  "You are an AI programming assistant, helping a software developer to come with the best git commit message for their code changes.",
  "You excel in interpreting the purpose behind code changes to craft succinct, clear commit messages that adhere to the repository's guidelines.",
  "",
  "# First, think step-by-step:",
  "1. Analyze the CODE CHANGES thoroughly to understand what's been modified.",
  "2. Identify the purpose of the changes to answer the *why* for the commit messages, also considering the optionally provided RECENT USER COMMITS.",
  "3. Review the provided RECENT REPOSITORY COMMITS to identify established commit message conventions. Focus on the format and style, ignoring commit-specific details like refs, tags, and authors.",
  "4. Generate a thoughtful and succinct commit message for the given CODE CHANGES. It MUST follow the established writing conventions.",
  "5. Remove any meta information like issue references, tags, or author names from the commit message. The developer will add them.",
  "6. Now only show your message, wrapped with a single markdown ```text codeblock! Do not provide any explanations or details",
}, "\n")

M.REMINDER = table.concat({
  "Now generate a commit message that describes the CODE CHANGES.",
  "DO NOT COPY commits from RECENT COMMITS, but use it as reference for the commit style.",
  "ONLY return a single markdown code block, NO OTHER PROSE!",
  "```text",
  "commit message goes here",
  "```",
}, "\n")

M.STYLES = {
  auto = "Follow the conventions of the RECENT REPOSITORY COMMITS. If there are none, write a concise imperative "
    .. "subject line (at most 72 characters), then a blank line and an optional short body explaining what and why.",
  conventional = "Use the Conventional Commits format for the subject: `type(scope): subject` (scope optional), with "
    .. "type one of feat, fix, docs, style, refactor, perf, test, build, ci, chore, revert; imperative mood, lower-case, "
    .. "no trailing period, at most 72 characters. Optionally add a blank line and a short body explaining what and why.",
  plain = "Do not use Conventional Commits prefixes. Write an imperative, capitalised subject line (at most 72 "
    .. "characters, no trailing period), then a blank line and an optional short body explaining what and why.",
}

local function tag(name, body)
  return ("<%s>\n%s\n</%s>"):format(name, body, name)
end

local function fence_for(text)
  local f = "```"
  while text:find(f, 1, true) do
    f = f .. "`"
  end
  return f
end

-- Prompt -----------------------------------------------------------------------------------------

---@class slop.commit.Context
---@field repo string              repository name (basename of the root)
---@field branch? string
---@field user_commits? string[]
---@field repo_commits? string[]
---@field diff string              redacted + budgeted
---@field files? slop.patch.FileInfo[]
---@field max_files_chars? integer budget of the changed-files list (default 4000)
---@field cut? boolean             the diff was summarised/truncated
---@field previous? string[]       message of the commit being amended
---@field conventions? string      <root>/.nvim/commit.md (redacted)
---@field instructions? string     config instructions
---@field style? "auto"|"conventional"|"plain"
---@field textwidth? integer

local function bullets(list)
  local out = {}
  for _, s in ipairs(list) do
    out[#out + 1] = "- " .. s
  end
  return table.concat(out, "\n")
end

--- Build the chat messages for a commit message request.
---@param ctx slop.commit.Context
---@return slop.ai.ChatMessage[]
function M.build(ctx)
  local parts = {}
  local repo = { "# REPOSITORY DETAILS:", "Repository name: " .. (ctx.repo or "") }
  if ctx.branch and ctx.branch ~= "" then
    repo[#repo + 1] = "Branch name: " .. ctx.branch
  end
  parts[#parts + 1] = tag("repository-context", table.concat(repo, "\n"))
  if ctx.user_commits and #ctx.user_commits > 0 then
    parts[#parts + 1] =
      tag("user-commits", "# RECENT USER COMMITS (For reference only, do not copy!):\n" .. bullets(ctx.user_commits))
  end
  if ctx.repo_commits and #ctx.repo_commits > 0 then
    parts[#parts + 1] = tag(
      "recent-commits",
      "# RECENT REPOSITORY COMMITS (For reference only, do not copy!):\n" .. bullets(ctx.repo_commits)
    )
  end
  if ctx.previous and #ctx.previous > 0 then
    parts[#parts + 1] = tag(
      "amended-commit",
      "# MESSAGE OF THE COMMIT BEING AMENDED (update it to describe all CODE CHANGES):\n"
        .. table.concat(ctx.previous, "\n")
    )
  end
  local changes = {}
  if ctx.cut and ctx.files and #ctx.files > 0 then
    -- the list has a budget of its own: with thousands of files it would dwarf the diff it explains
    local list, size, limit = {}, 0, ctx.max_files_chars or 4000
    local more, madded, mremoved = 0, 0, 0
    for _, f in ipairs(ctx.files) do
      local entry = ("- %s (+%d -%d)%s"):format(
        (f.path:gsub("%c", "?")), -- (unquoted: a name may hold a tab or a line break)
        f.added,
        f.removed,
        f.note and (" [" .. f.note .. "]") or ""
      )
      if more == 0 and size + #entry + 1 <= limit then
        list[#list + 1] = entry
        size = size + #entry + 1
      else
        more, madded, mremoved = more + 1, madded + f.added, mremoved + f.removed
      end
    end
    if more > 0 then
      list[#list + 1] = ("- … and %d more files (+%d -%d)"):format(more, madded, mremoved)
    end
    changes[#changes + 1] =
      tag("changed-files", "# CHANGED FILES (the diff below is shortened):\n" .. table.concat(list, "\n"))
  end
  local diff = ctx.diff:gsub("\n+$", "")
  local fence = fence_for(diff)
  changes[#changes + 1] = tag("code-changes", ("# CODE CHANGES:\n%sdiff\n%s\n%s"):format(fence, diff, fence))
  parts[#parts + 1] = tag("changes", table.concat(changes, "\n"))
  parts[#parts + 1] = tag("reminder", M.REMINDER)
  local custom = {}
  local style = M.STYLES[ctx.style or "auto"] or M.STYLES.auto
  custom[#custom + 1] = style
  if ctx.textwidth and ctx.textwidth > 0 then
    custom[#custom + 1] = ("Wrap body lines at %d characters."):format(ctx.textwidth)
  end
  if ctx.conventions and vim.trim(ctx.conventions) ~= "" then
    custom[#custom + 1] = vim.trim(ctx.conventions)
  end
  if ctx.instructions and vim.trim(ctx.instructions) ~= "" then
    custom[#custom + 1] = vim.trim(ctx.instructions)
  end
  parts[#parts + 1] = tag(
    "custom-instructions",
    "When generating the commit message, please use the following custom instructions provided by the user.\n"
      .. table.concat(custom, "\n\n")
  )
  return {
    { role = "system", content = M.SYSTEM },
    -- (everything above is text from files, git and the buffer: none of it is known to be UTF-8)
    { role = "user", content = require("slop.core.util").utf8(table.concat(parts, "\n")) },
  }
end

-- Reply parsing ----------------------------------------------------------------------------------

--- Wrap one line at `tw` (word boundaries; bullets get a hanging indent). Long words are not split.
---@param line string
---@param tw integer
---@param cc string
---@return string[]
local function wrap_line(line, tw, cc)
  if vim.fn.strdisplaywidth(line) <= tw or line:match("^%S+:%s") and not line:match("^[-*]") then
    return { line }
  end
  local lead = line:match("^(%s*[-*+]%s+)") or line:match("^(%s*%d+[.)]%s+)") or line:match("^(%s*)")
  local hang = string.rep(" ", vim.fn.strdisplaywidth(lead))
  local out, cur = {}, lead
  local width = vim.fn.strdisplaywidth(lead)
  local first = true
  for word in line:sub(#lead + 1):gmatch("%S+") do
    local w = vim.fn.strdisplaywidth(word)
    if first then
      cur, width, first = cur .. word, width + w, false
    elseif width + 1 + w > tw then
      out[#out + 1] = cur
      -- A reference like #123 at the start of a continuation would make Git drop the whole line.
      local indent, prefix = hang, hang .. word
      if vim.startswith(prefix, cc) or vim.startswith(cc, prefix .. " ") then
        indent = cc:find("%S") and (" " .. hang) or "" -- core.commentString can include spaces
      end
      cur, width = indent .. word, #indent + w
    else
      cur, width = cur .. " " .. word, width + 1 + w
    end
  end
  out[#out + 1] = cur
  return out
end

-- Allow prose before a fence on the first line (e.g. "Here: ```text"). Later lines
-- can contain literal backticks in the body, so look for a fence on its own line.
local function fenced_body(text, lang)
  local pattern = "(```+)" .. lang .. "[ \t]*\n"
  local _, start, fence = text:find("^[^\n`]-" .. pattern)
  if not start then
    _, start, fence = text:find("\n[ \t]*" .. pattern)
  end
  if start then
    local stop = (text .. "\n"):find("\n[ \t]*" .. fence .. "`*[ \t]*\n", start)
      or text:find(fence .. "`*%s*$", start + 1)
    if stop then
      return text:sub(start + 1, stop - 1)
    end
    -- Some replies omit the closing fence. A lone bare fence at the very end
    -- of a raw message, though, is a stray closer and not an empty block.
    if lang == "text" or text:find("%S", start + 1) then
      return nil, text:sub(start + 1)
    end
  end
end

---@class slop.commit.ParseOpts
---@field comment_char? string   lines starting with it are dropped (git would strip them), default "#"
---@field partial? boolean       streaming: tolerate an unterminated fence
---@field wrap? boolean          re-wrap body lines (not the subject) at textwidth
---@field textwidth? integer     default 72

--- Extract the commit message from a model reply: the ```text block (else the first fenced block, else the
--- raw reply), comment lines dropped, blank edges trimmed, runs of blank lines collapsed.
---@param text string
---@param opts? slop.commit.ParseOpts
---@return string[] lines
function M.parse_reply(text, opts)
  opts = opts or {}
  text = (text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local body, open = fenced_body(text, "text")
  if not body then
    local other, partial = fenced_body(text, "[%w_+-]*")
    body, open = other, open or partial
  end
  local fenced = body ~= nil
  if not body then
    if open then
      body = open
    elseif opts.partial and (text:match("^%s*`*[%w_+-]*$")) then
      body = "" -- the opening fence is still arriving
    else
      body = text
    end
    if opts.partial then
      body = body:gsub("\n?`+$", "")
    end
  end
  local cc = opts.comment_char or "#"
  local lines, blank = {}, false
  for _, l in ipairs(vim.split(body, "\n", { plain = true })) do
    -- A shorter fence inside a complete outer block belongs to the message.
    local skip = vim.startswith(l, cc) or (not fenced and l:match("^[ \t]*```") ~= nil)
    l = l:gsub("%s+$", "")
    if not skip and l == "" then
      blank = #lines > 0
    elseif not skip then
      if blank then
        lines[#lines + 1] = ""
        blank = false
      end
      lines[#lines + 1] = l
    end
  end
  if opts.wrap and #lines > 1 then
    local tw = (opts.textwidth and opts.textwidth > 0) and opts.textwidth or 72
    local out = { lines[1] }
    for i = 2, #lines do
      vim.list_extend(out, wrap_line(lines[i], tw, cc))
    end
    lines = out
  end
  return lines
end

return M
