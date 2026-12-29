--- doc: doc-comment styles, prompt building and answer parsing (pure apart from reading buffers).
---@class slop.doc.prompt
local M = {}

local api = vim.api

--- Built-in styles (name -> instructions). `styles[<ft>]` in the config is one of these names or free text.
---@type table<string, string>
M.STYLES = {
  luals = "LuaLS / EmmyLua annotations: `---` lines. A short summary line, then `---@param name type description` "
    .. "for every parameter (`name?` when optional) and `---@return type name? description` for return values. "
    .. "For a class/table use `---@class Name` and `---@field name type description`.",
  jsdoc = "JSDoc block `/** ... */` with ` * ` continuation lines: a summary, then `@param {Type} name description`, "
    .. "`@returns {Type} description` and `@throws` where relevant. In TypeScript omit the {Type} parts that the "
    .. "signature already states.",
  docstring = 'A Python docstring with triple double quotes ("""), PEP 257: a one-line summary, a blank line, then '
    .. "details; document Args, Returns and Raises (Google style) when there are any. Output ONLY the docstring: it "
    .. "is inserted as the first statement of the body.",
  godoc = "Go doc comment: `//` lines that start with the name of the item (`// Name does ...`), full sentences, "
    .. "no @tags.",
  rustdoc = "Rust doc comment: `///` lines in Markdown: a summary line, then details; `# Arguments`, `# Returns`, "
    .. "`# Errors`, `# Panics` and `# Examples` sections only where relevant.",
  javadoc = "Javadoc block `/** ... */` with ` * ` continuation lines: a summary sentence, then `@param name "
    .. "description`, `@return description` and `@throws Type description` where relevant.",
  kdoc = "KDoc block `/** ... */` with ` * ` continuation lines: a summary, then `@param name description`, "
    .. "`@return description` and `@throws Type description` where relevant; Markdown allowed.",
  doxygen = "Doxygen block `/** ... */` with ` * ` continuation lines: `@brief` summary, then `@param name "
    .. "description` (`@param[out]` for output pointers) and `@return description` where relevant.",
  phpdoc = "PHPDoc block `/** ... */` with ` * ` continuation lines: a summary, then `@param type $name description`, "
    .. "`@return type description` and `@throws Type description` where relevant.",
  shell = "A `#` comment block above the function: a summary, then `# Arguments:` (`#   $1 - description`), "
    .. "`# Outputs:` and `# Returns:` sections where relevant (Google shell style).",
  yard = "YARD: `#` comment lines: a summary, then `@param name [Type] description`, `@return [Type] description` "
    .. "and `@raise [Error] description` where relevant.",
}

--- Default style per filetype.
---@type table<string, string>
M.FILETYPES = {
  lua = "luals",
  javascript = "jsdoc",
  javascriptreact = "jsdoc",
  typescript = "jsdoc",
  typescriptreact = "jsdoc",
  tsx = "jsdoc",
  vue = "jsdoc",
  svelte = "jsdoc",
  python = "docstring",
  go = "godoc",
  rust = "rustdoc",
  java = "javadoc",
  kotlin = "kdoc",
  c = "doxygen",
  cpp = "doxygen",
  objc = "doxygen",
  php = "phpdoc",
  sh = "shell",
  bash = "shell",
  zsh = "shell",
  ruby = "yard",
}

local KIND_LABEL = { func = "function", class = "class", type = "type" }

--- Style instructions for a filetype: cfg.styles[ft] (style name or free text) > built-in > commentstring.
---@param ft string
---@param styles? table<string, string>
---@param commentstring? string
---@return string
function M.style(ft, styles, commentstring)
  local s = (styles or {})[ft] or M.FILETYPES[ft]
  if s and M.STYLES[s] then
    return M.STYLES[s]
  end
  if s and s ~= "" then
    return s
  end
  local syn = require("slop.modules.doc.langs").syntax_for(ft, commentstring)
  if syn and syn.line[1] then
    return ("The language's line comments: lines starting with `%s `; a summary, then parameters and return value."):format(
      syn.line[1]
    )
  end
  if syn and syn.block then
    return ("A block comment `%s ... %s`; a summary, then parameters and return value."):format(
      syn.block[1],
      syn.block[2]
    )
  end
  return "The idiomatic documentation comment of this language."
end

--- System prompt.
---@param target slop.doc.Target
---@param style string
---@param instructions? string
---@return string
function M.system(target, style, instructions)
  local secrets = require("slop.core.secrets")
  local parts = {
    "You write documentation comments for source code.",
    "Output ONLY the doc comment"
      .. (target.docstring and " (the docstring)" or "")
      .. ": no code, no signature, no explanations. A single fenced block is fine; nothing outside it.",
    "Style: " .. secrets.redact_text(style),
    "Rules:",
    "- Describe what the item does, its parameters, return values, errors and side effects where relevant.",
    "- Be concise and accurate; never invent behaviour the code does not show.",
    "- If an existing doc comment is given, return its complete updated replacement: keep what is still correct "
      .. "(and its wording), fix what is outdated, add what is missing.",
    "- `" .. secrets.placeholder() .. "` marks a hidden secret; never guess it.",
  }
  if instructions and vim.trim(instructions) ~= "" then
    parts[#parts + 1] = "Extra instructions: " .. secrets.redact_text(vim.trim(instructions))
  end
  return (secrets.redact_text(table.concat(parts, "\n"), target.buf))
end

---@param lines string[]
---@param max integer
---@return string[] lines, boolean cut
local function budget(lines, max)
  local out, n = {}, 0
  for _, l in ipairs(lines) do
    n = n + #l + 1
    if n > max then
      return out, true
    end
    out[#out + 1] = l
  end
  return out, false
end

---@param lines string[]
---@param max integer
---@return string[]
local function budget_tail(lines, max)
  local out, n = {}, 0
  for i = #lines, 1, -1 do
    n = n + #lines[i] + 1
    if n > max then
      break
    end
    table.insert(out, 1, lines[i])
  end
  return out
end

---@class slop.doc.MessageOpts
---@field context_lines integer   lines of surrounding code (before + after) and of file head
---@field max_chars integer       budget for the item's code

--- User message: path, filetype, target, budgeted context, the item's code and its existing doc (all redacted).
---@param target slop.doc.Target
---@param opts slop.doc.MessageOpts
---@return string text, string? name  safe for progress messages too
function M.message(target, opts)
  local secrets = require("slop.core.secrets")
  local buf = target.buf
  local bft = vim.bo[buf].filetype
  local ft = target.filetype or bft
  local fence = ft ~= "" and ft or "text"
  local path = api.nvim_buf_get_name(buf)
  -- vim.fs.relpath expands environment variables. A literal '$' in a filename must stay literal.
  local rel = "[No Name]"
  if path ~= "" and not path:find("[$%c]") then
    local project = require("slop.core.project")
    local candidate = vim.fs.relpath(project.root(buf), path) or vim.fs.basename(path)
    local _, masked = secrets.redact_text(candidate, buf)
    if masked == 0 then
      rel = candidate
    end
  end
  local filetype = bft ~= "" and bft or "none"
  if ft ~= bft then
    filetype = ("%s, the item is embedded %s code"):format(filetype, ft)
  end
  local function get(s, e)
    return (secrets.redact_lines(buf, api.nvim_buf_get_lines(buf, s, e, false), s))
  end
  local function block(lines)
    return "```" .. fence .. "\n" .. table.concat(lines, "\n") .. "\n```"
  end
  local s, e = target.rows[1], target.rows[2]
  local lc = api.nvim_buf_line_count(buf)
  local code, cut = budget(get(s, e + 1), opts.max_chars)
  -- Computed names can include string literals. Never reconstruct a name which a source-aware
  -- provider removed (its rules can depend on the row or surrounding declaration).
  local name = target.name
  if name then
    local _, masked = secrets.redact_text(name, buf)
    if masked > 0 or name:find("%c") or not table.concat(code, "\n"):find(name, 1, true) then
      name = nil
    end
  end
  local parts = {
    ("File: %s (filetype %s)"):format(rel, filetype),
    ("Document the %s%s (lines %d-%d)."):format(
      KIND_LABEL[target.kind] or target.kind,
      name and (" `" .. name .. "`") or "",
      s + 1,
      e + 1
    ),
  }
  local n = opts.context_lines
  local doc_s = math.min(target.range[1], s)
  if n > 0 then
    local ctx_chars = n * 120
    local head_e = math.min(math.floor(n / 2), doc_s)
    local before_s = math.max(head_e, doc_s - n)
    local ctx = {}
    if head_e > 0 then
      vim.list_extend(ctx, get(0, head_e))
      if before_s > head_e then
        ctx[#ctx + 1] = "…"
      end
    end
    vim.list_extend(ctx, budget_tail(get(before_s, doc_s), ctx_chars))
    local after = budget(get(e + 1, math.min(lc, e + 1 + math.floor(n / 2))), ctx_chars)
    if #ctx > 0 or #after > 0 then
      local body = vim.deepcopy(ctx)
      body[#body + 1] = "<<< the item to document is here >>>"
      vim.list_extend(body, after)
      parts[#parts + 1] = "Surrounding code (context only):\n" .. block(body)
    end
  end
  if cut then
    code[#code + 1] = "… (truncated)"
  end
  parts[#parts + 1] = "Code to document:\n" .. block(code)
  if #target.doc > 0 then
    parts[#parts + 1] = "Existing doc comment (update it):\n"
      .. block((secrets.redact_lines(buf, target.doc, target.range[1])))
  end
  -- Also cover interpolated metadata (filetype, fence names, etc.) in the final payload.
  return (secrets.redact_text(table.concat(parts, "\n\n"), buf)), name
end

-- Answer --------------------------------------------------------------------------------------------

local function trim_blank(lines)
  while #lines > 0 and not lines[#lines]:match("%S") do
    lines[#lines] = nil
  end
  while #lines > 0 and not lines[1]:match("%S") do
    table.remove(lines, 1)
  end
  return lines
end

-- A docstring or block comment can itself contain fenced examples. Once the doc has started,
-- a fence belongs to it; an example alone must never replace a truncated surrounding doc.
---@param text string
---@param begins fun(line: string): boolean
---@return string[][] candidates, string? err
local function candidates(text, begins)
  -- Only leading reasoning blocks are metadata. A doc can describe literal <think> tags.
  text = (text or ""):gsub("\r", "")
  local start = 1
  while text:find("^%s*<think>", start) do
    local _, last = text:find("</think>", start, true)
    if not last then
      return {}, "the AI answer has an unterminated reasoning block"
    end
    start = last + 1
  end
  local lines = trim_blank(vim.split(text:sub(start), "\n", { plain = true }))
  if #lines == 0 then
    return {}, "the AI answer is empty (a reasoning model may need a higher max_tokens)"
  end
  local out = {}
  for i, l in ipairs(lines) do
    if l:match("^%s*```") then
      for j = i + 1, #lines do
        if lines[j]:match("^%s*```%s*$") then
          out[#out + 1] = trim_blank(vim.list_slice(lines, i + 1, j - 1))
          if #out >= 8 then
            break
          end
        end
      end
      return out, #out == 0 and "the AI answer has an unterminated code fence" or nil
    elseif begins(vim.trim(l)) then
      break
    end
  end
  return { lines }
end

local function starts(s, prefix)
  return prefix ~= "" and s:sub(1, #prefix) == prefix
end

local function matches(text, patterns)
  for _, pattern in ipairs(patterns or {}) do
    if text:match(pattern) then
      return true
    end
  end
  return false
end

--- The leading comment of `lines` (line comments / block comments) and how many of `lines` it takes (0: none).
--- Empty lines between two comments are a paragraph break the model did not prefix: between line comments they
--- become one bare leader line (`---`, `//`), so that the doc stays a single block above the item.
---@param lines string[]
---@param syntax slop.doc.Syntax
---@return string[] doc, integer n, string? err
local function comment_prefix(lines, syntax)
  local open, close = syntax.block and syntax.block[1], syntax.block and syntax.block[2]
  local function block(t)
    if open == "--[[" then
      local equals = t:match("^%-%-%[(=*)%[")
      if equals then
        return "--[" .. equals .. "[", "]" .. equals .. "]"
      end
    elseif open and starts(t, open) then
      return open, close
    end
  end
  --- The leader a line comment starts with, as written: `---` for the leader `--`, `///` for `//`.
  ---@param t string  trimmed line
  ---@return string?
  local function leader_of(t)
    for _, leader in ipairs(syntax.line) do
      if starts(t, leader) then
        local e, last = #leader, leader:sub(-1)
        while t:sub(e + 1, e + 1) == last do
          e = e + 1
        end
        return t:sub(1, e)
      end
    end
    return nil
  end
  local doc, i = {}, 1
  local bare ---@type string?  indentation + leader of the line comment before (nil after a block comment)
  local gap ---@type string?  pending paragraph break, only emitted before another line comment
  while i <= #lines do
    local t = vim.trim(lines[i])
    local opening, closing = block(t)
    -- An echoed directive stays with the item. Lines inside a block are literal examples.
    local directive = matches(t, syntax.directives)
    if t == "" then
      gap = bare
    elseif matches(t, syntax.skip) then
      return {}, 0, "the proposed comment starts with a file directive, inner doc or attribute"
    elseif opening then
      local j, rest, pos, depth = i, t, #opening + 1, 1
      while true do
        local cpos = rest:find(closing, pos, true)
        local nested = syntax.nested and rest:find(opening, pos, true)
        if nested and (not cpos or nested < cpos) then
          depth, pos = depth + 1, nested + #opening
        elseif cpos then
          depth, pos = depth - 1, cpos + #closing
          if depth == 0 then
            if vim.trim(rest:sub(pos)) ~= "" then
              return {}, 0
            end
            break
          end
        else
          j = j + 1
          if j > #lines then
            return {}, 0 -- unterminated block
          end
          rest, pos = lines[j], 1
        end
      end
      if not directive then
        if syntax.detached and syntax.detached(vim.list_slice(lines, i, j)) then
          return {}, 0, "the proposed comment documents a separate declaration or file"
        end
        vim.list_extend(doc, lines, i, j)
        bare, gap = nil, nil
      end
      i = j
    elseif not directive then
      local leader = leader_of(t)
      if not leader then
        break
      end
      if matches(t, syntax.unsafe_line) then
        return {}, 0, "the proposed line comment could change the following code"
      end
      if gap then
        doc[#doc + 1] = gap
        gap = nil
      end
      doc[#doc + 1] = lines[i]
      bare = lines[i]:match("^%s*") .. leader
    end
    i = i + 1
  end
  return doc, #doc > 0 and i - 1 or 0
end

local DELIMS = { '"""', "'''" }

--- Python docstrings are constant text, never bytes or formatted expressions.
---@param l string?
---@return string? delim, string? rest
local function docstring_open(l)
  local t = vim.trim(l or "")
  local body = t:gsub("^[rRuU]", "")
  for _, d in ipairs(DELIMS) do
    if starts(body, d) then
      return d, body:sub(#d + 1)
    end
  end
  return nil
end

--- Number of leading lines forming one Python docstring, 0 when none.
---@param lines string[]
---@return integer
local function docstring_prefix(lines)
  local d, rest = docstring_open(lines[1])
  if not d then
    return 0
  end
  local i = 1
  while true do
    local cpos = rest:find(d, 1, true)
    while cpos and #(rest:sub(1, cpos - 1):match("\\*$")) % 2 == 1 do
      cpos = rest:find(d, cpos + 1, true) -- an escaped quote cannot close the string
    end
    if cpos then
      if vim.trim(rest:sub(cpos + #d)) ~= "" then
        return 0
      end
      return i
    end
    i = i + 1
    if i > #lines then
      return 0
    end
    rest = lines[i]
  end
end

---@param l string
---@return string
local function norm(l)
  return (vim.trim(l):gsub("[%s{;:]+$", ""))
end

--- Does `l` echo the item's code? Its text (without a trailing `{`, `;` or `:`) equals a line of the item, or
--- it is a prefix of one (`int f(int a);` for `int f(int a) { ... }`).
---@param l string
---@param code string[]  normalized item lines
---@return boolean
local function echoed(l, code)
  local t = norm(l)
  if #t < 3 then
    return false
  end
  for _, c in ipairs(code) do
    if c == t or (#t >= 6 and c:sub(1, #t) == t) then
      return true
    end
  end
  return false
end

---@param lines string[]
---@return integer
local function min_indent(lines)
  local m
  for _, l in ipairs(lines) do
    if l:match("%S") then
      local w = #(l:match("^%s*"))
      m = m and math.min(m, w) or w
    end
  end
  return m or 0
end

--- Re-indent `lines` (common indentation removed) to `indent`. The opening quotes of a Python docstring
--- must align with the body even when the model indented the rest of the text less.
---@param lines string[]
---@param indent string
---@param docstring? boolean
---@return string[]
function M.reindent(lines, indent, docstring)
  local base_first = min_indent(lines)
  local base_rest = base_first
  if docstring and #lines > 1 then
    base_first = #(lines[1]:match("^%s*"))
    local last = vim.trim(lines[#lines])
    if last == '"""' or last == "'''" then
      base_rest = min_indent(vim.list_slice(lines, 2))
    end
  end
  local out = {}
  for i, l in ipairs(lines) do
    if l:match("%S") then
      local base = i == 1 and base_first or base_rest
      out[i] = indent .. l:sub(base + 1)
    else
      out[i] = ""
    end
  end
  return out
end

-- A line leader alone cannot tell whether the answer ends the comment too early or consumes
-- the declaration below it. Parse the proposed text with a complete, known next statement.
-- In particular, Rust block comments nest, and Lua long comments have variable delimiters.
local probes = {
  lua = "local x",
  c = "int x;",
  cpp = "int x;",
  php = "function f() {}",
  php_only = "function f() {}",
  rust = "fn f() {}",
  javascript = "const x = 1;",
  typescript = "const x = 1;",
  tsx = "const x = 1;",
  java = "class X {}",
}

local function standalone(lang, lines)
  local prefix = lang == "php" and "<?php\n" or ""
  local row = #lines + (prefix == "" and 0 or 1)
  local text = prefix .. table.concat(lines, "\n") .. "\n" .. probes[lang] .. "\n"
  local parser = vim.treesitter.get_string_parser(text, lang)
  local root = parser:parse(false)[1]:root()
  if root:has_error() then
    return false
  end
  for node in root:iter_children() do
    local r, c = node:range()
    if r == row and c == 0 then
      return not node:type():find("comment", 1, true)
    elseif not node:type():find("comment", 1, true) and not (r == 0 and node:type() == "php_tag") then
      return false
    end
  end
  return false
end

--- Parse a model answer into doc lines for `target`. Code fences, leading <think> blocks and echoes are dropped; the
--- rest must be comment lines (python: one docstring), else an error is returned.
---@param text string
---@param target slop.doc.Target
---@param code string[]  the item's lines (to recognize echoes)
---@param syntax? slop.doc.Syntax
---@return string[]? lines, string? err
function M.parse(text, target, code, syntax)
  if not target.docstring and not syntax then
    return nil,
      ("no comment syntax known for filetype '%s' (set 'commentstring')"):format(
        target.filetype or vim.bo[target.buf].filetype
      )
  end
  local function begins(l)
    if target.docstring then
      return docstring_open(l) ~= nil
    end
    for _, leader in ipairs(syntax.line) do
      if starts(l, leader) then
        return true
      end
    end
    return syntax.block ~= nil and starts(l, syntax.block[1])
  end
  local choices, problem = candidates(text, begins)
  if problem then
    return nil, problem
  end
  local known, exact = {}, {}
  for _, l in ipairs(code) do
    exact[vim.trim(l)] = true -- short echoed lines like `}` also count
    local n = norm(l)
    if #n >= 3 then
      known[#known + 1] = n
    end
  end

  local function is_echo(line)
    return line == "" or exact[line] or echoed(line, known)
  end

  local function echoes_only(lines, first)
    for i = first, #lines do
      if not is_echo(vim.trim(lines[i])) then
        return false
      end
    end
    return true
  end

  ---@param lines string[]
  ---@return string[]? doc, string? err
  local function docstring(lines)
    local n = docstring_prefix(lines)
    if n == 0 then
      return nil, "the AI answer is not a docstring"
    end
    if not echoes_only(lines, n + 1) then
      return nil, "the AI answer contains code after the docstring"
    end
    return M.reindent(vim.list_slice(lines, 1, n), target.indent, true)
  end

  ---@param lines string[]
  ---@return string[]? doc, string? err
  local function comment(lines)
    ---@cast syntax slop.doc.Syntax
    local doc, n, err = comment_prefix(lines, syntax)
    if n == 0 then
      return nil, err or "the AI answer is not a comment or has an invalid block delimiter"
    end
    for _, l in ipairs(doc) do
      if matches(vim.trim(l), syntax.unsafe) then
        return nil, "the proposed comment could change the following code"
      end
    end
    if not echoes_only(lines, n + 1) then
      return nil, "the AI answer contains code after the comment"
    end
    doc = M.reindent(doc, target.indent)
    if probes[target.lang] then
      local ok, safe = pcall(standalone, target.lang, doc)
      if not ok or not safe then
        return nil, "the parser could not verify a standalone comment before the declaration"
      end
    end
    return doc
  end

  -- the first reading of the answer that is a doc; else what was wrong with the likeliest one
  local first_err
  for _, lines in ipairs(choices) do
    -- Drop an echoed header, including short lines of a split signature. Stop at the doc even
    -- if its summary also occurs in the source (an update to an existing Python docstring).
    local first = 1
    while lines[first] and not begins(vim.trim(lines[first])) and is_echo(vim.trim(lines[first])) do
      first = first + 1
    end
    if first > 1 then
      lines = vim.list_slice(lines, first)
    end
    local doc, err
    if target.docstring then
      doc, err = docstring(lines)
    else
      doc, err = comment(lines)
    end
    if doc then
      return doc
    end
    first_err = first_err or err
  end
  return nil, first_err or "the AI answer is not a comment"
end

return M
