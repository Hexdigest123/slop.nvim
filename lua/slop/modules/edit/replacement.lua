--- Replacement-text protocol: extraction (with fallbacks) and validation of the agent's answer. Pure.
---
--- Order: the last complete <slop:replacement> block -> diffs of rejected edits for this file -> the last fenced
--- code block -> error. Validation strips CR, rejects nested tags and "<redacted>" placeholders the original did
--- not contain, normalises the trailing newline of linewise regions and restores a dropped base indentation.
---@class slop.edit.replacement
local M = {}

M.OPEN = "<slop:replacement>"
M.CLOSE = "</slop:replacement>"

local function strip_edges(s)
  s = s:gsub("^[ \t]*\r?\n", "", 1)
  s = s:gsub("\r?\n[ \t]*$", "", 1)
  return s
end

-- Pair fence lines even when the body is empty. Exclude the whole line ending before the close:
-- a leftover CR would become an extra newline during characterwise validation.
local function fenced(s, single)
  if single and not s:find("^%s*```") then
    return nil
  end
  local first, width, last
  for pos, line, after in (s .. "\n"):gmatch("()([^\n]*)\n()") do
    local ticks, info = line:match("^[ \t]*(```+)(.*)$")
    if ticks and not first then
      first, width = after, #ticks
    elseif ticks and #ticks >= width and not info:find("%S") then
      if single and s:find("%S", after) then
        return nil
      end
      last = s:sub(first, pos - 1):gsub("\r?\n$", "")
      first = nil
    end
  end
  if single and first then
    -- Some replies put the final ticks directly after the replacement.
    local stop = s:find(("`"):rep(width) .. "%s*$", first)
    if stop then
      return s:sub(first, stop - 1)
    end
  end
  return last
end

--- Unwrap content that is entirely one fenced code block.
---@param s string
---@return string
function M.unfence(s)
  return fenced(s, true) or s
end

--- Some agents drop "slop:" from the close. Accept that at the end of the block
--- or at the start of a line followed by whitespace, so a quoted tag stays in the code.
local function closing_tag(block)
  local full = block:find(M.CLOSE, 1, true)
  local short = block:match("\n[ \t]*()</replacement>%s") or block:find("</replacement>%s*$")
  if not short or (full and full < short) then
    return full
  end
  -- An XML element named "replacement" needs an unambiguous outer close.
  local xml = block:find("<replacement[%s>]")
  if xml and xml < short then
    return full
  end
  -- Prefer a full close unless it is mentioned in prose on the short close's line.
  if full and block:sub(short, full):find("\n", 1, true) then
    return full
  end
  return short
end

--- Content of the last complete replacement block.
---@param text string
---@param keep_fence? boolean              keep a code fence that wraps the whole block (the region is one)
---@return string? content, string? err  "nested" or "unterminated" for malformed blocks
function M.from_tag(text, keep_fence)
  local open_start, open_end = text:find(M.OPEN, 1, true)
  if not open_end then
    return nil
  end
  local last, unclosed
  while open_end do
    -- Prose can mention the opener before a real block. A second closing
    -- tag after that block makes it nested, never a safe replacement.
    local next_start, next_end = text:find(M.OPEN, open_end + 1, true)
    local block = text:sub(open_end + 1, next_start and next_start - 1 or -1)
    local close = closing_tag(block)
    if close then
      if unclosed and closing_tag(block:sub(close + 1)) then
        return nil, "nested"
      end
      last = block:sub(1, close - 1)
      unclosed = false
    else
      if next_start then
        local before = text:sub(1, open_start - 1)
        if before:match("^%s*$") or before:match("\n[ \t]*$") then
          return nil, "nested"
        end
      end
      unclosed = true
    end
    open_start, open_end = next_start, next_end
  end
  if not last then
    return nil, "unterminated"
  end
  last = strip_edges(last)
  return keep_fence and last or M.unfence(last)
end

--- Content of the last fenced code block.
---@param text string
---@return string?
function M.from_fence(text)
  return fenced(text, false)
end

---@class slop.edit.ReplaceCtx
---@field path? string                     absolute path of the buffer
---@field old_text string                  original region text
---@field file_before? string              file text before the region
---@field file_after? string               file text after the region

--- The region's part of a whole-file text, when the text keeps everything before and after the region.
---@param text string
---@param before string
---@param after string
---@return string?
local function cut_file(text, before, after)
  if #text >= #before + #after and text:sub(1, #before) == before and (after == "" or text:sub(-#after) == after) then
    return text:sub(#before + 1, #text - #after)
  end
end

--- Count up to two matches, including overlapping ones.
---@param s string
---@param sub string
---@return integer
local function count(s, sub)
  local first = s:find(sub, 1, true)
  if not first then
    return 0
  end
  return s:find(sub, first + 1, true) and 2 or 1
end

--- The new text of the region, when a diff replaces the whole file. A fragment that is not found in the region
--- must not pass for one: with nothing of the file around the region on one side (a region up to the first or the
--- last line, or the whole buffer) any text "keeps" that side, so the diff's old text has to be the file as we know
--- it; with text on both sides, the new text keeping both is evidence enough.
---@param old string?  the diff's old text (nil: the file is new to the agent, its new text is the whole file)
---@param new string
---@param ctx slop.edit.ReplaceCtx
---@return string?
local function whole_file(old, new, ctx)
  local before, after = ctx.file_before, ctx.file_after
  if not before or not after then
    return nil
  end
  if old and (before == "" or after == "") then
    local file = before .. ctx.old_text .. after
    if old ~= file and old ~= file .. "\n" then
      return nil
    end
  end
  -- whole-file contents usually end with the file's final newline, which buffer text never has
  return new:sub(-1) == "\n" and cut_file(new:sub(1, -2), before, after) or cut_file(new, before, after)
end

--- Apply ACP diffs ({path, oldText, newText}) of rejected edits for our file to the region: a fragment that occurs
--- exactly once in the region is replaced there, a diff of the whole file is cut down to the region; anything else
--- (a fragment that is not there, or more than once) is skipped. A repeated diff counts once: agents retry a
--- rejected edit.
---@param diffs table[]
---@param ctx slop.edit.ReplaceCtx
---@return string?
function M.from_diffs(diffs, ctx)
  local region = ctx.old_text
  local applied = false
  local seen = {} ---@type table<string, true>
  for _, d in ipairs(diffs or {}) do
    if
      type(d) == "table"
      and type(d.newText) == "string"
      and (not ctx.path or not d.path or vim.fs.normalize(d.path, { expand_env = false }) == ctx.path)
    then
      -- Neovim snapshots use LF, even for files the agent reads with CRLF.
      local old = type(d.oldText) == "string" and d.oldText ~= "" and d.oldText:gsub("\r\n", "\n") or nil
      local new = d.newText:gsub("\r\n", "\n")
      local key = (old or "") .. "\0" .. new
      if not seen[key] then
        seen[key] = true
        if old and count(region, old) == 1 then
          local s, e = region:find(old, 1, true)
          region = region:sub(1, s - 1) .. new .. region:sub(e + 1)
          applied = true
        else
          local cut = whole_file(old, new, ctx)
          if cut then
            region = cut
            applied = true
          end
        end
      end
    end
  end
  return applied and region or nil
end

--- Extract the replacement from the agent's answer.
---@param message string                   concatenated agent message text
---@param ctx slop.edit.ReplaceCtx
---@param diffs? table[]                   diffs of rejected edit permissions / tool calls
---@return string? text, string source_or_err  source = "tag"|"diff"|"fence"
function M.extract(message, ctx, diffs)
  -- a region that is itself one fenced block (Markdown) keeps its fences
  local tag, terr = M.from_tag(message or "", fenced(ctx and ctx.old_text or "", true) ~= nil)
  if tag then
    return tag, "tag"
  end
  -- A fence inside a cut-off Markdown replacement is only a piece of the requested text.
  if terr == "nested" then
    return nil, "the answer contains nested <slop:replacement> blocks"
  elseif terr == "unterminated" then
    return nil, "the answer ended inside a <slop:replacement> block (truncated?)"
  end
  local d = M.from_diffs(diffs or {}, ctx)
  if d then
    return d, "diff"
  end
  local fence = M.from_fence(message or "")
  if fence then
    return fence, "fence"
  end
  return nil, "the agent did not return a <slop:replacement> block"
end

local function min_indent(lines)
  local best
  for _, l in ipairs(lines) do
    if l:find("%S") then
      local ind = l:match("^[ \t]*")
      if not best or #ind < #best then
        best = ind
      end
    end
  end
  return best
end

--- Did the agent drop the base indentation `base` of `old` in `new`? A line at column 0 alone does not say so: a
--- label, a preprocessor line or the body of a heredoc belongs there. The lines both texts share tell: they kept
--- their indentation, or lost exactly `base`. The first line counts most (an edit usually keeps it, and it stands
--- where the region's first line stood); without any shared line, a first line at column 0 means dropped.
---@param old string[]
---@param new string[]
---@param base string
---@return boolean
local function dropped_indent(old, new, base)
  local indents = {} ---@type table<string, table<string, true>>  text -> its indentations in `old`
  local old_first ---@type {[1]: string, [2]: string}?  indentation and text of the first line with text
  for _, l in ipairs(old) do
    local ind, text = l:match("^([ \t]*)(.-)%s*$")
    if text ~= "" then
      old_first = old_first or { ind, text }
      indents[text] = indents[text] or {}
      indents[text][ind] = true
    end
  end
  local kept, dropped = 0, 0
  local first ---@type {[1]: string, [2]: string}?
  for _, l in ipairs(new) do
    local ind, text = l:match("^([ \t]*)(.-)%s*$")
    if text ~= "" then
      first = first or { ind, text }
      local known = indents[text]
      if known and known[ind] then
        kept = kept + 1
      elseif known and known[base .. ind] then
        dropped = dropped + 1
      end
    end
  end
  if not first or not old_first then
    return false
  end
  if first[2] == old_first[2] then
    return base .. first[1] == old_first[1]
  end
  if kept ~= dropped then
    return dropped > kept
  end
  return first[1] == ""
end

--- Re-indent `new` to the base indentation of `old` when the agent dropped it entirely.
---@param old string[]
---@param new string[]
---@return string[]
function M.reindent(old, new)
  local base_old, base_new = min_indent(old), min_indent(new)
  if not base_old or base_old == "" or not base_new or base_new ~= "" then
    return new
  end
  if not dropped_indent(old, new, base_old) then
    return new
  end
  local out = {}
  for i, l in ipairs(new) do
    out[i] = l:find("%S") and (base_old .. l) or l
  end
  return out
end

---@class slop.edit.ValidateCtx
---@field old_text string
---@field linewise boolean
---@field placeholder? string               default "<redacted>"

--- Validate and normalise a replacement.
---@param text string
---@param ctx slop.edit.ValidateCtx
---@return string[]? lines, string? err
function M.validate(text, ctx)
  if type(text) ~= "string" then
    return nil, "no replacement"
  end
  text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  if text:find(M.OPEN, 1, true) or text:find(M.CLOSE, 1, true) then
    return nil, "the replacement contains nested <slop:replacement> tags"
  end
  local ph = ctx.placeholder or "<redacted>"
  if text:find(ph, 1, true) and not ctx.old_text:find(ph, 1, true) then
    return nil, ("the replacement contains the secret placeholder %s"):format(ph)
  end
  -- a region whose last line is empty ends with "\n" itself: its replacement's final newline is that line
  if ctx.linewise and text:sub(-1) == "\n" and ctx.old_text:sub(-1) ~= "\n" then
    text = text:sub(1, -2)
  end
  local lines = vim.split(text, "\n", { plain = true })
  if ctx.linewise then
    if text == "" then
      lines = {}
    else
      lines = M.reindent(vim.split(ctx.old_text, "\n", { plain = true }), lines)
    end
  end
  return lines
end

return M
