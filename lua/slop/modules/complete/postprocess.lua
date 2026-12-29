--- Pure post-processing of completion candidates. OWNER: complete.
---
--- Heuristics ported from microsoft/vscode-copilot-chat completions-core (MIT, (c) Microsoft Corporation):
---   * repetition filter (KMP prefix function over the reversed tail tokens, anomalyDetection.ts)
---   * "already in document" duplicate-of-next-line rejection (suggestions.ts)
---   * closing-bracket de-duplication against the following lines (maybeSnipCompletion)
---   * rest-of-line suffix overlap for mid-line completions (checkSuffix)
---   * indentation normalisation to the buffer's expandtab/shiftwidth (normalizeIndent.ts)
---   * block-end truncation while streaming (blockTrimmer / isBlockBodyFinished idea, indentation based here)
---   * middle-of-line request gate (xtab/common/inlineSuggestion.ts isValidMiddleOfTheLineFromTextAfterCursor)
---@class slop.complete.postprocess
local M = {}

---@class slop.complete.PPContext
---@field before string                    current line up to the cursor
---@field after string                     rest of the current line
---@field next_lines? string[]             following document lines (up to ~20)
---@field multiline? boolean               false = keep only the first line
---@field max_lines? integer               default 20
---@field expandtab? boolean
---@field tabstop? integer
---@field chat? boolean                    candidate came from a chat model (extra trimming)

--- Copilot: requests in the middle of a line only when the rest of the line is closers / punctuation.
---@param after string
---@return boolean
function M.valid_mid_line(after)
  local rest = vim.trim(after or "")
  return rest:match("^[%)>}%]\"'`]*%s*[:{;,]?%s*$") ~= nil
end

local function indent_width(s, ts)
  local w = 0
  for c in (s:match("^[ \t]*") or ""):gmatch(".") do
    if c == "\t" then
      w = w + ts - (w % ts)
    else
      w = w + 1
    end
  end
  return w
end
M.indent_width = indent_width

local CLOSER_LINE = {
  "^%s*[%)%]}>]+[;,%)]*%s*$",
  "^%s*}%s*,%s*%b[]%s*%)+[;,]?%s*$", -- useEffect(... }, [dependencies]);
  "^%s*}%s*while%s*%b()%s*;?%s*$",
  "^%s*end%f[%W][%s%)%],;]*$",
  "^%s*fi%s*$",
  "^%s*done%s*$",
  "^%s*esac%s*$",
  "^%s*</[%w%-_:%.]+>%s*$",
}

-- A dedented clause still belongs to the same statement. Keep its body
-- until the clause itself ends, including any subsequent catch / finally.
local function continuation(line)
  local clause = vim.trim(line):gsub("^}%s*", "")
  clause = clause:gsub(":%s*#.*$", ":"):gsub("{%s*//.*$", "{") -- e.g. else:  # fallback
  return clause:match("^else%s*[{:]?$")
    or clause:match("^else%s+if%f[%W].*{$")
    or clause:match("^elseif%f[%W].*%f[%w]then$")
    or clause:match("^elseif%s*%b()%s*[{:]$") -- PHP
    or clause:match("^elif%f[%W].*:$")
    or clause:match("^elif%s+.+%f[%w]then$") -- shell
    or clause:match("^elsif%s+%S") -- Ruby
    or clause:match("^elsif%b()$")
    or clause:match("^rescue$")
    or clause:match("^rescue%s+%S")
    or clause:match("^ensure$")
    or clause:match("^except%f[%W].*:$")
    or clause:match("^catch%f[%W].*{$")
    or clause:match("^finally%s*[{:]$")
end

local function first_doc_line(next_lines)
  for _, l in ipairs(next_lines or {}) do
    if l:match("%S") then
      return l
    end
  end
  return nil
end

-- A bare `}` is redundant before `},` or `} else {`. The reverse would
-- discard the new clause. Requiring a closer also keeps `end` before `endpoint()`.
local function repeated_closer(candidate, following)
  return candidate == following or (vim.startswith(following, candidate) and M.is_closer(following))
end

---@param line string
---@return boolean
function M.is_closer(line)
  if continuation(line) then
    return true
  end
  for _, p in ipairs(CLOSER_LINE) do
    if line:match(p) then
      return true
    end
  end
  return false
end

--- Tokens for the repetition filter: identifier runs and single punctuation characters.
---@param text string
---@return string[]
function M.tokens(text)
  local out = {}
  local i = 1
  while i <= #text do
    local s, e = text:find("^[%w_]+", i)
    if s then
      out[#out + 1] = text:sub(s, e)
      i = e + 1
    else
      local c = text:sub(i, i)
      if not c:match("%s") then
        out[#out + 1] = c
      end
      i = i + 1
    end
  end
  return out
end

local REPETITION =
  { { max_len = 1, last = 10 }, { max_len = 10, last = 30 }, { max_len = 20, last = 45 }, { max_len = 30, last = 60 } }

local function kmp(pattern)
  local pi = { [1] = 0 }
  local k = 0
  for q = 2, #pattern do
    while k > 0 and pattern[k + 1] ~= pattern[q] do
      k = pi[k]
    end
    if pattern[k + 1] == pattern[q] then
      k = k + 1
    end
    pi[q] = k
  end
  return pi
end

--- Copilot's isRepetitive: the tail of the completion is a short pattern repeated many times.
---@param text string
---@return boolean
function M.is_repetitive(text)
  local toks = M.tokens(text)
  local rev = {}
  for i = #toks, 1, -1 do
    rev[#rev + 1] = toks[i]
  end
  for _, cfg in ipairs(REPETITION) do
    if #rev >= cfg.last then
      local pat = vim.list_slice(rev, 1, cfg.last)
      local pi = kmp(pat)
      local period = cfg.last - pi[cfg.last]
      if period <= cfg.max_len then
        return true
      end
    end
  end
  return false
end

--- Cut a multi-line completion where the block that contains the cursor ends. The base indentation is the cursor
--- line's; when the completion opens a deeper block (its first body line is indented more), a line back at the base
--- level ends it; otherwise a line indented less than the base does. A closer at that point is kept.
--- Returns the cut text and whether a cut happened.
---@param text string
---@param pctx slop.complete.PPContext
---@return string text, boolean cut
function M.trim_block(text, pctx)
  local lines = vim.split(text, "\n", { plain = true })
  local ts = pctx.tabstop or 8
  local base = indent_width(pctx.before or "", ts)
  local first = (pctx.before or "") .. lines[1]
  local nxt = first_doc_line(pctx.next_lines)
  local next_indent = nxt and indent_width(nxt, ts)
  -- The existing body continues below the cursor, or the document already
  -- has a branch here. A plain closing line still permits a new branch.
  local function has_branch(indent)
    return next_indent and (next_indent > indent or (next_indent == indent and continuation(nxt)))
  end
  local deeper = continuation(first) and true
  if deeper and not (pctx.before or ""):match("%S") and has_branch(indent_width(first, ts)) then
    return "", true
  end
  if lines[1]:match("%S") and not deeper and M.is_closer(first) then
    return lines[1], true
  end
  for i = 2, #lines do
    local l = lines[i]
    if l:match("%S") then
      local w = indent_width(l, ts)
      if deeper == nil then
        deeper = w > base
      end
      if w <= base and continuation(l) then
        if has_branch(w) then
          return table.concat(vim.list_slice(lines, 1, i - 1), "\n"), true
        end
        base, deeper = w, true
      elseif w <= base and M.is_closer(l) then
        return table.concat(vim.list_slice(lines, 1, i), "\n"), true
      elseif w < base or (deeper and w == base) then
        return table.concat(vim.list_slice(lines, 1, i - 1), "\n"), true
      end
    end
  end
  return text, false
end

--- Remove trailing completion lines that only close brackets and duplicate the next document lines: the same
--- closer at the same indentation. A closer indented differently closes another block: the `end` of the `if` a
--- suggestion opens is no duplicate of the enclosing function's `end` on the next line.
---@param text string
---@param next_lines string[]
---@param tabstop? integer                  width of a tab when comparing indentation (default 8)
---@return string
function M.snip_closers(text, next_lines, tabstop)
  local ts = tabstop or 8
  local lines = vim.split(text, "\n", { plain = true })
  local doc = {}
  for _, l in ipairs(next_lines or {}) do
    if l:match("%S") then
      doc[#doc + 1] = l
    end
    if #doc >= #lines - 1 then
      break
    end
  end
  if #doc == 0 then
    return text
  end
  -- Only a suffix of the trailing closers may be redundant: an inner
  -- `end` can be new even when the document supplies the outer `end`.
  local closers = {}
  for i = #lines, 2, -1 do
    if lines[i]:match("%S") then
      if #closers == #doc or not M.is_closer(lines[i]) then
        break
      end
      table.insert(closers, 1, i)
    end
  end
  for start, first in ipairs(closers) do
    for i = start, #closers do
      local line, following = lines[closers[i]], doc[i - start + 1]
      if
        indent_width(line, ts) ~= indent_width(following, ts)
        or not repeated_closer(vim.trim(line), vim.trim(following))
      then
        break
      end
      if i == #closers then
        return (table.concat(lines, "\n", 1, first - 1):gsub("%s+$", ""))
      end
    end
  end
  return text
end

local OPENS = { ["("] = true, ["["] = true, ["{"] = true, ["<"] = true }
local OPENER_OF = { [")"] = "(", ["]"] = "[", ["}"] = "{", [">"] = "<" }

local function angle_bracket(s, i)
  local left = s:sub(i - 1, i - 1)
  if s:sub(i + 1, i + 1) == "=" or (s:sub(i, i) == ">" and left:match("[=-]")) then
    return false -- comparisons and arrows
  end
  -- Space inside a generic is legal, including `List< Map< K, V > > ;`.
  -- A spaced comparison (`x < y`) has an operand on the right.
  return not (left:match("%s") and s:find("^[ \t]+[^%s%)%]}>:;,{]", i + 1))
end

--- Bracket closers in `s` without an opener before them, and the quote `s` ends inside of (if any). Brackets inside
--- strings do not count. `quotes`: the characters that delimit strings; `angle`: `<` `>` are brackets too (but not
--- in ` < `, `<=`, `->`, `=>`, ` > `).
---@param s string
---@param quotes table<string, boolean>
---@param angle boolean
---@return integer unmatched, string? quote
local function scan(s, quotes, angle)
  local depth = { ["("] = 0, ["["] = 0, ["{"] = 0, ["<"] = 0 }
  local unmatched, quote = 0, nil
  local i, n = 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" then
      i = i + 1 -- an escaped character
    elseif c == "\n" then
      quote = nil -- a string ends with its line (an apostrophe in a comment must not hide the lines below)
    elseif quote then
      if c == quote then
        quote = nil
      end
    elseif quotes[c] then
      quote = c
    elseif OPENS[c] then
      if c ~= "<" or (angle and angle_bracket(s, i)) then
        depth[c] = depth[c] + 1
      end
    elseif OPENER_OF[c] and (c ~= ">" or (angle and angle_bracket(s, i))) then
      local o = OPENER_OF[c]
      if depth[o] > 0 then
        depth[o] = depth[o] - 1
      else
        unmatched = unmatched + 1
      end
    end
    i = i + 1
  end
  return unmatched, quote
end

--- How many bytes at the end of `text` repeat the rest of the line?
---@param before string
---@param text string
---@param after string
---@param rest string
---@return integer
local function rest_overlap(before, text, after, rest)
  local closers = rest:match("^[%)%]}>\"'`]+") or ""
  if #closers > 0 and #closers < #rest then
    -- `){` and `) {` echo the same suffix. Count bytes in the reply;
    -- the document supplies its own spacing on insertion.
    local tail = text:match("%S([ \t]*[:{;,])$")
    if tail and vim.trim(rest:sub(#closers + 1)) == tail:sub(-1) then
      rest = closers .. tail
    end
  end
  if not vim.endswith(text, rest) then
    -- A stream may have reached only the first closer in `));`. Never
    -- treat a partial word as an echo when mid_line = "always".
    local n = math.min(#text, #closers)
    while n > 0 and text:sub(-n) ~= closers:sub(1, n) do
      n = n - 1
    end
    if n == 0 then
      return 0
    end
    rest = closers:sub(1, n)
  elseif #closers > 0 and #closers < #rest then
    -- Check just the leading closers: the `{` in an echoed `}] {`
    -- would otherwise mask the redundant `}`.
    text = text:sub(1, #text - #rest + #closers)
  end
  if not rest:find("[%)%]}>\"'`]") then
    return #rest
  end
  local angle = rest:find(">", 1, true) ~= nil
  local quotes = { ['"'] = true, ["'"] = true, ["`"] = true }
  local base, open = scan(before .. after, quotes, angle)
  while open do
    -- the line itself leaves this quote open (an apostrophe in a comment): it delimits no string here
    quotes[open] = nil
    base, open = scan(before .. after, quotes, angle)
  end
  local unmatched, quote = scan(before .. text .. after, quotes, angle)
  if quote then
    return #rest
  end
  local extra = unmatched - base
  if extra <= 0 then
    return 0
  end
  -- In f(g(|)) the reply len(x)) overlaps both closers but owns one.
  local brackets = rest:match("^[%)%]}>]+") or ""
  return #rest - math.max(0, #brackets - extra)
end

--- Mid-line: if the completion ends with the existing rest of the line, drop that ending (no duplicates on accept).
--- A closer that belongs to the completion itself stays (see rest_overlap()).
---@param text string
---@param after string
---@param before? string                    the line up to the cursor (to match brackets and quotes)
---@return string
function M.trim_rest_of_line(text, after, before)
  local rest = vim.trim(after or "")
  if rest == "" then
    return text
  end
  before = before or ""
  local function strip(s)
    s = s:gsub("%s+$", "")
    local n = rest_overlap(before, s, after, rest)
    if n == 0 then
      return nil
    end
    s = s:sub(1, #s - n)
    if after:match("^%s") then
      s = s:gsub("[ \t]+$", "")
    end
    return s
  end
  local stripped = strip(text)
  if stripped then
    return stripped
  end
  -- the rest of the line at the end of the FIRST line of a multi-line completion
  local first, more = text:match("^([^\n]*)(\n.*)$")
  local head = first and strip(first)
  return head and head .. more or text
end

--- Normalise indentation of lines 2.. to the buffer style.
---@param text string
---@param pctx slop.complete.PPContext
---@return string
function M.normalize_indent(text, pctx)
  local ts = pctx.tabstop or 8
  local lines = vim.split(text, "\n", { plain = true })
  for i = 2, #lines do
    local ws, rest = lines[i]:match("^([ \t]*)(.*)$")
    if ws ~= "" then
      local w = indent_width(ws, ts)
      if pctx.expandtab then
        ws = string.rep(" ", w)
      elseif pctx.expandtab == false then
        ws = string.rep("\t", math.floor(w / ts)) .. string.rep(" ", w % ts)
      end
      lines[i] = ws .. rest
    end
  end
  return table.concat(lines, "\n")
end

--- Is the (one-line) candidate the next non-blank line of the document again? A closer only at the same
--- indentation: the `end` of an inner block in front of the enclosing block's `end` is not a duplicate.
---@param text string
---@param pctx slop.complete.PPContext
---@return boolean
local function in_document(text, pctx)
  local nxt = first_doc_line(pctx.next_lines)
  local t = vim.trim(text)
  if not nxt then
    return false
  end
  if not M.is_closer(t) then
    return t == vim.trim(nxt)
  end
  -- the buffer line the candidate ends up in: the cursor line, or its own after a line break
  local line = (text:find("\n", 1, true) and "" or (pctx.before or "")) .. text:match("[^\n]*$")
  local ts = pctx.tabstop or 8
  return M.is_closer(line) and repeated_closer(t, vim.trim(nxt)) and indent_width(line, ts) == indent_width(nxt, ts)
end

-- Chat models sometimes put a line break before an inline answer. Discard
-- one blank preamble line only when we need a single line inside existing
-- text. Preserve newlines that start a block, including after `def f():`.
local function normalize_reply(text, pctx)
  text = text:gsub("\r\n", "\n"):gsub("\r$", "") -- a chunk can end between CR and LF
  if pctx.chat and pctx.multiline == false and (pctx.after or ""):match("%S") then
    text = text:gsub("^[ \t]*\n", "", 1)
  end
  return text
end

-- Chat models sometimes repeat the typed indentation or last word. Decide
-- where the block ends using the same first line as the final insertion.
local function chat_lead(pctx)
  if pctx.chat then
    local before = pctx.before or ""
    return before:match("^%s+$") or before:match("(%S%S+)$")
  end
end

local function strip_echo(text, pctx)
  local lead = chat_lead(pctx)
  if lead and vim.startswith(text, lead) then
    return text:sub(#lead + 1), lead
  end
  return text, ""
end

--- Processing applied while streaming: returns the text to display and whether generation can stop now.
---@param text string
---@param pctx slop.complete.PPContext
---@return string display, boolean done
function M.partial(text, pctx)
  text = normalize_reply(text, pctx)
  if pctx.multiline == false then
    local nl = text:find("\n", 1, true)
    if nl then
      return text:sub(1, nl - 1), true
    end
    return text, false
  end
  local max = pctx.max_lines or 20
  local lines = vim.split(text, "\n", { plain = true })
  -- only judge complete lines (the last one may still grow)
  local complete = math.min(#lines - 1, max)
  if complete > 0 or complete == max then
    local body, echo = strip_echo(table.concat(lines, "\n", 1, complete), pctx)
    local cut, was_cut = M.trim_block(body, pctx)
    if was_cut or complete == max then
      return echo .. cut, true -- keep the raw prefix for preview() and process()
    end
  end
  return text, false
end

--- The streamed text as it is shown (and can be accepted) before the reply is complete: processed like a finished
--- candidate, so that accepting early inserts nothing the finished suggestion would have dropped (a chat model's
--- repeat of the typed word, the rest of the line, a closer or a line the document already has).
---@param text string                      as cut by partial()
---@param pctx slop.complete.PPContext
---@return string
function M.preview(text, pctx)
  local lead = chat_lead(pctx)
  if lead and #text < #lead and vim.startswith(lead, text) then
    return "" -- may still turn out to repeat what was typed: nothing to show yet
  end
  return M.process(text, pctx)
end

--- Full processing of a final candidate. Returns "" when the candidate should be dropped.
---@param text string
---@param pctx slop.complete.PPContext
---@return string
function M.process(text, pctx)
  text = normalize_reply(text or "", pctx)
  text = strip_echo(text, pctx)
  if pctx.multiline == false then
    local nl = text:find("\n", 1, true)
    if nl then
      text = text:sub(1, nl - 1)
    end
  else
    local lines = vim.split(text, "\n", { plain = true })
    local max = pctx.max_lines or 20
    if #lines > max then
      text = table.concat(vim.list_slice(lines, 1, max), "\n")
    end
    text = (M.trim_block(text, pctx))
    text = M.snip_closers(text, pctx.next_lines or {}, pctx.tabstop)
  end
  text = M.trim_rest_of_line(text, pctx.after or "", pctx.before or "")
  if (pctx.after or ""):match("%S") then
    text = text:gsub("\n%s*$", "") -- text follows on this line: keep trailing spaces
  else
    text = text:gsub("%s+$", "")
  end
  if not text:match("%S") then
    return ""
  end
  if in_document(text, pctx) then
    return ""
  end
  if M.is_repetitive(text) then
    return ""
  end
  return M.normalize_indent(text, pctx)
end

--- Process + dedupe a list of candidates (order kept).
---@param items string[]
---@param pctx slop.complete.PPContext
---@return string[]
function M.process_all(items, pctx)
  local out, seen = {}, {}
  for _, it in ipairs(items or {}) do
    local t = M.process(it, pctx)
    if t ~= "" and not seen[t] then
      seen[t] = true
      out[#out + 1] = t
    end
  end
  return out
end

return M
