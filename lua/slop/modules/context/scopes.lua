--- context: which scope header rows a window shows (pure treesitter, no rendering).
---
--- A context node is a node whose type is in the language's list (M.types, or the user's `node_types`), or, for
--- languages without a list, a core.ts scope kind (function/method/class) or a generic control-flow / literal type.
--- Its header runs from the declaration (after any leading annotations) to the last row before its body.
local M = {}

local api = vim.api

---@class slop.context.Candidate
---@field row integer   0-based start row
---@field col integer   0-based start col (byte)
---@field last integer  last header row (inclusive)

---@class slop.context.Group
---@field row integer   first source row (0-based)
---@field col integer
---@field rows integer  number of rows shown

--- Context node types per treesitter language.
---@type table<string, string[]>
M.types = {
  lua = {
    "function_declaration",
    "function_definition",
    "if_statement",
    "elseif_statement",
    "else_statement",
    "for_statement",
    "while_statement",
    "repeat_statement",
    "do_statement",
    "table_constructor",
  },
  c = {
    "function_definition",
    "if_statement",
    "else_clause",
    "for_statement",
    "while_statement",
    "do_statement",
    "switch_statement",
    "case_statement",
    "struct_specifier",
    "union_specifier",
    "enum_specifier",
    "initializer_list",
    "preproc_if",
    "preproc_ifdef",
  },
  python = {
    "function_definition",
    "class_definition",
    "if_statement",
    "elif_clause",
    "else_clause",
    "for_statement",
    "while_statement",
    "with_statement",
    "try_statement",
    "except_clause",
    "finally_clause",
    "match_statement",
    "case_clause",
    "dictionary",
    "list",
  },
  javascript = {
    "function_declaration",
    "generator_function_declaration",
    "function_expression",
    "function",
    "arrow_function",
    "method_definition",
    "class_declaration",
    "class",
    "if_statement",
    "else_clause",
    "for_statement",
    "for_in_statement",
    "while_statement",
    "do_statement",
    "switch_statement",
    "switch_case",
    "switch_default",
    "try_statement",
    "catch_clause",
    "object",
    "jsx_element",
  },
  go = {
    "function_declaration",
    "method_declaration",
    "func_literal",
    "type_declaration",
    "if_statement",
    "for_statement",
    "expression_switch_statement",
    "type_switch_statement",
    "select_statement",
    "expression_case",
    "type_case",
    "communication_case",
    "default_case",
    "composite_literal",
  },
  rust = {
    "function_item",
    "impl_item",
    "trait_item",
    "struct_item",
    "enum_item",
    "union_item",
    "mod_item",
    "macro_definition",
    "if_expression",
    "else_clause",
    "match_expression",
    "match_arm",
    "for_expression",
    "while_expression",
    "loop_expression",
    "closure_expression",
    "struct_expression",
  },
  java = {
    "class_declaration",
    "interface_declaration",
    "enum_declaration",
    "record_declaration",
    "method_declaration",
    "constructor_declaration",
    "lambda_expression",
    "if_statement",
    "for_statement",
    "enhanced_for_statement",
    "while_statement",
    "do_statement",
    "switch_expression",
    "switch_block_statement_group",
    "try_statement",
    "catch_clause",
    "finally_clause",
  },
  ruby = {
    "class",
    "module",
    "method",
    "singleton_method",
    "if",
    "elsif",
    "else",
    "unless",
    "while",
    "until",
    "for",
    "case",
    "when",
    "begin",
    "do_block",
    "block",
    "hash",
  },
  bash = {
    "function_definition",
    "if_statement",
    "elif_clause",
    "else_clause",
    "for_statement",
    "c_style_for_statement",
    "while_statement",
    "case_statement",
    "case_item",
  },
  vim = {
    "function_definition",
    "if_statement",
    "elseif_statement",
    "else_statement",
    "for_loop",
    "while_loop",
    "try_statement",
  },
  markdown = { "section" },
  json = { "object", "array" },
  yaml = { "block_mapping_pair", "block_sequence_item" },
  toml = { "table", "table_array_element" },
  html = { "element" },
}
M.types.cpp = vim.list_extend(vim.deepcopy(M.types.c), {
  "class_specifier",
  "namespace_definition",
  "template_declaration",
  "lambda_expression",
  "for_range_loop",
  "try_statement",
  "catch_clause",
})
M.types.typescript = vim.list_extend(vim.deepcopy(M.types.javascript), {
  "interface_declaration",
  "enum_declaration",
  "internal_module",
  "abstract_class_declaration",
  "object_type",
})
M.types.tsx = M.types.typescript
M.types.jsonc = M.types.json

-- generic context types for languages without a list: <head>[_..._<tail>]
local CONTROL = {
  ["if"] = true,
  ["else"] = true,
  elif = true,
  ["elseif"] = true,
  elsif = true,
  ["for"] = true,
  foreach = true,
  ["while"] = true,
  ["do"] = true,
  loop = true,
  ["repeat"] = true,
  switch = true,
  case = true,
  match = true,
  try = true,
  catch = true,
  except = true,
  finally = true,
  with = true,
  unless = true,
  ["until"] = true,
  when = true,
  select = true,
}
local CONTROL_TAILS = { "_statement$", "_expression$", "_loop$", "_arm$", "_block$", "_case$", "_item$" }
-- `for_in_clause`, `for_numeric_clause` are parts of a header, `else_clause` is a branch
local CLAUSES =
  { ["else"] = true, elif = true, ["elseif"] = true, except = true, catch = true, case = true, finally = true }
local LITERALS = { object = true, dictionary = true, table_constructor = true, hash = true }

---@param t string
---@param lang? string
---@return boolean
function M.generic(t, lang)
  if LITERALS[t] then
    return true
  end
  local head, rest = t:match("^(%l+)(.*)$")
  if head and CONTROL[head] then
    if rest == "" or (CLAUSES[head] and rest:match("_clause$")) then
      return true
    end
    for _, tail in ipairs(CONTROL_TAILS) do
      if rest:match(tail) then
        return true
      end
    end
  end
  return require("slop.core.ts").classify(t, lang) ~= nil
end

local sets = setmetatable({}, { __mode = "k" }) ---@type table<string[], table<string, true>>

--- Is a node of type `t` in language `lang` a context node?
---@param lang string
---@param t string
---@param user? table<string, string[]>  config node_types (replaces the built-in list of that language)
---@return boolean
function M.is_context(lang, t, user)
  local list = (user and user[lang]) or M.types[lang]
  if not list then
    return M.generic(t, lang)
  end
  local set = sets[list]
  if not set then
    set = {}
    for _, v in ipairs(list) do
      set[v] = true
    end
    sets[list] = set
  end
  return set[t] == true
end

-- Body detection: the header ends where the body starts.
local BODY_FIELDS = { body = true, consequence = true }
local BODY_TYPES = {
  block = true,
  body = true,
  compound_statement = true,
  statement_block = true,
  declaration_list = true,
  field_declaration_list = true,
  enumerator_list = true,
  class_body = true,
  interface_body = true,
  enum_body = true,
  function_body = true,
  body_statement = true,
  do_block = true,
  do_group = true,
  suite = true,
}

-- A header is a handful of children (keyword, name, parameters, ...) before the body. A node without a body (a
-- literal, a list) can have 100k children (a big JSON array, a data table): walking them all on every cursor move
-- took ~150 ms, so the search for the body stops after this many.
local MAX_HEADER_CHILDREN = 64

-- A decoration can take several rows. Start at the declaration itself so the name survives a short
-- max_lines and a jump lands on the declaration. Java groups annotations and keywords in `modifiers`.
local DECORATIONS = {
  annotation = true,
  marker_annotation = true,
  attribute_declaration = true,
  attribute_list = true,
  attribute_specifier = true,
  decorator = true,
}

---@param node TSNode
---@param lang string
---@return integer? row, integer? col
local function header_start(node, lang)
  local t = node:type()
  if lang == "markdown" and t == "section" then
    -- The Markdown parser also wraps everything before the first heading in a section, even blank lines.
    local heading = node:named_child(0)
    if not heading or (heading:type() ~= "atx_heading" and heading:type() ~= "setext_heading") then
      return nil
    end
    return heading:start()
  end
  if t:match("_declaration$") or t:match("_definition$") or t == "class" then
    local first = node:child(0)
    local modifiers = lang == "java" and first and first:type() == "modifiers" and first or nil
    local child = modifiers and modifiers:child(0) or first
    if child and DECORATIONS[child:type()] then
      for _ = 1, MAX_HEADER_CHILDREN do
        child = child:next_sibling()
        if not child and modifiers then
          child, modifiers = modifiers:next_sibling(), nil
        end
        if not child then
          break
        end
        if not DECORATIONS[child:type()] and not child:extra() then
          return child:start()
        end
      end
    end
  end
  return node:start()
end

--- Last header row of `node`: the end row of the last child before its body (comments ignored); the start row when
--- the node has no body (literals, case labels, sections).
---@param node TSNode
---@param lang? string
---@return integer
function M.header_last(node, lang)
  local srow = node:start()
  local last = srow
  local n = 0
  for child, field in node:iter_children() do
    local t = child:type()
    if (field and BODY_FIELDS[field]) or BODY_TYPES[t] or t:match("_body$") then
      return last
    end
    n = n + 1
    if n > MAX_HEADER_CHILDREN then
      break -- no body among the first children: a literal / list
    end
    if t ~= "comment" then
      local sr, _, er, ec = child:range()
      if ec == 0 and er > sr then
        er = er - 1
      end
      last = math.max(last, er)
      -- Lua omits the block node for an empty or comment-only body.
      if lang == "lua" and (t == "parameters" or t == "then" or t == "do") then
        return last
      end
    end
  end
  return srow
end

--- The buffer's parser with trees that are up to date for `rows` (main tree + injections around them).
---
--- Without `on_ready` an outdated tree is parsed at once, however long that takes. With it nothing blocks: a tree
--- that is still valid (the highlighter parsed it for the last redraw) is used as it is, an outdated one is parsed
--- the way the highlighter does it (LanguageTree:parse() with a callback: 3 ms slices between other events, one
--- shared run when the highlighter asks for the same rows) and `on_ready` is called when that is done. After a text
--- change a synchronous parse took 15 ms (a 9000-line Markdown file) to 150 ms (a 100k-line data table), on every
--- typed character.
---@param buf integer
---@param rows? {[1]: integer, [2]: integer}|{[1]: integer, [2]: integer}[]  a row range or a sorted list of them
---@param on_ready? fun()  called once the trees are up to date, unless they were at once
---@return vim.treesitter.LanguageTree? parser  nil without a parser
---@return boolean ready  false: being parsed, `on_ready` follows
function M.parser(buf, rows, on_ready)
  local parser = require("slop.core.ts").parser(buf)
  if not parser then
    return nil, false
  end
  local vok, valid = pcall(parser.is_valid, parser, nil, rows)
  if vok and valid then
    return parser, true
  end
  if not on_ready then
    if not pcall(parser.parse, parser, rows) then
      return nil, false
    end
    return parser, true
  end
  local returned = false
  local pok, trees = pcall(parser.parse, parser, rows, function(err)
    -- (a parse that fits into its first slice calls back before parse() returns: nothing to announce then;
    -- after a timeout the tree is still outdated: the next event asks again)
    if returned and not err then
      on_ready()
    end
  end)
  returned = true
  if not pok then
    return nil, false
  end
  return parser, trees ~= nil
end

--- Every context node enclosing (row, col), in all language trees, outermost first, one per start row (the outermost
--- of a row wins; its header covers the longest header of that row). Multi-line nodes only.
---@param buf integer
---@param row integer
---@param col integer?  nil = end of the line
---@param user? table<string, string[]>
---@param on_ready? fun()  do not block on an outdated tree (see M.parser)
---@return slop.context.Candidate[]|false|nil  nil without a parser, false while the buffer is being parsed
---@return integer? error_row  start of an ERROR enclosing the lookup, if any
function M.candidates(buf, row, col, user, on_ready)
  local parser, ready = M.parser(buf, require("slop.core.ts").parse_ranges(buf, row), on_ready)
  if not parser then
    return nil
  end
  if not ready then
    return false
  end
  -- A Python method or C case can end before trailing blanks. At or beyond its exclusive end, use the
  -- last nonblank character's first byte. Avoid scanning the whole line for ordinary interior lookups.
  if col ~= 0 then
    local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    col = col or #line
    if not line:find("%S", col + 1) then
      local last = line:match("^.*()%S")
      if last then
        col = last - 1 + vim.str_utf_start(line, last)
      end
    end
  end
  local found = {} ---@type slop.context.Candidate[]
  local error_row
  parser:for_each_tree(function(tstree, ltree)
    if not tstree then
      return
    end
    local root = tstree:root()
    local rsr, _, rer = root:range()
    if row < rsr or row > rer then
      return
    end
    local lang = ltree:lang()
    local node = root:named_descendant_for_range(row, col, row, col)
    while node do
      local srow, _, erow = node:range()
      if node:type() == "ERROR" then
        error_row = math.min(error_row or srow, srow)
      end
      if erow > srow and srow <= row and M.is_context(lang, node:type(), user) then
        local start, col0 = header_start(node, lang)
        if start and col0 and start <= row and erow > start then
          found[#found + 1] = { row = start, col = col0, last = math.max(start, M.header_last(node, lang)) }
        end
      end
      node = node:parent()
    end
  end)
  table.sort(found, function(a, b)
    if a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col -- nested scopes can share both their first and last rows
  end)
  local out = {} ---@type slop.context.Candidate[]
  for _, f in ipairs(found) do
    local prev = out[#out]
    if prev and prev.row == f.row then
      prev.last = math.max(prev.last, f.last)
    else
      out[#out + 1] = f
    end
  end
  return out, error_row
end

--- Pick the groups whose start rows are hidden: scrolled above `top` or covered by the groups picked before them.
---@param cands slop.context.Candidate[]
---@param top integer  0-based topline
---@param limit integer  rows the context may cover (the pos row is never covered)
---@param cfg table  context config
---@param pos? fun(row: integer): integer  screen rows from the topline to `row`, negative above it (default
---  `row - top`; folds and wrapped lines make them differ)
---@return slop.context.Group[], integer height
function M.pick(cands, top, limit, cfg, pos)
  pos = pos or function(row)
    return row - top
  end
  local max = cfg.max_lines > 0 and math.min(cfg.max_lines, limit) or limit
  if max <= 0 then
    return {}, 0
  end
  local groups, h = {}, 0 ---@type slop.context.Group[], integer
  for i, c in ipairs(cands) do
    -- Include a start under the separator if it fits. A start at `max` could only push other headers out.
    local p = pos(c.row)
    if (p < h or (cfg.separator and h > 0 and p == h)) and p < max then
      local n = math.min(c.last - c.row + 1, cfg.multiline_threshold, max)
      -- A nested scope may start within the outer header. Count their shared rows only once.
      if cands[i + 1] then
        n = math.min(n, cands[i + 1].row - c.row)
      end
      -- Trim before testing the next start: a row exposed by trimming mustn't push out more parents.
      while h + n > max and cfg.trim_scope ~= "inner" and p <= h do
        -- Removing the last start at or above the topline would make every remaining start visible.
        if pos((groups[2] or c).row) > 0 then
          break
        end
        h = h - table.remove(groups, 1).rows
      end
      if h + n > max or p > h then
        break
      end
      groups[#groups + 1] = { row = c.row, col = c.col, rows = n }
      h = h + n
    end
  end
  -- trimming removed rows that hid later starts: drop the groups whose start row is now visible below the float,
  -- else that line shows twice (one drawn exactly over its own row is harmless)
  local kept, kh = {}, 0 ---@type slop.context.Group[], integer
  for _, g in ipairs(groups) do
    if pos(g.row) <= kh then
      kept[#kept + 1] = g
      kh = kh + g.rows
    end
  end
  return kept, kh
end

---@param buf integer
---@param row integer
---@return integer
local function indent_col(buf, row)
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  return #(line:match("^%s*"))
end

--- Autoindent on a new line can put the cursor just beyond a method or case body. Supplement the current
--- tree with parents of the preceding statement. A dedent drops inner scopes, and a closing `}` or `end`
--- at the header's indentation must not bring a finished scope back. Compare display columns for tabs.
local function include_indented(buf, row, cands, cfg, on_ready)
  local prev = vim.fn.prevnonblank(row + 1)
  if prev == 0 or prev == row + 1 then
    return true
  end
  local indent = math.min(vim.fn.virtcol(".") - 1, vim.fn.indent(prev))
  if indent <= 0 then
    return true
  end
  local above = M.candidates(buf, prev - 1, nil, cfg.node_types, on_ready)
  if not above then
    return above ~= false -- false means this lookup also needs the background parse
  end
  local seen = {}
  for _, c in ipairs(cands) do
    seen[c.row] = true
  end
  for _, c in ipairs(above) do
    if not seen[c.row] and vim.fn.indent(c.row + 1) < indent then
      cands[#cands + 1] = c
    end
  end
  table.sort(cands, function(a, b)
    return a.row < b.row
  end)
  return true
end

--- The context of a window: groups (outer -> inner) and their total height. nil when the buffer has no parser;
--- false (with `on_ready`) while the buffer is being parsed, the number then being the rows a float may cover now.
---@param win integer
---@param cfg table  context config
---@param limit integer  max rows (window height minus what must stay visible)
---@param on_ready? fun()  do not block on an outdated tree (see M.parser)
---@param recover? fun(win: integer, cands: slop.context.Candidate[], error_row: integer)
---@return slop.context.Group[]|false|nil, integer
function M.compute(win, cfg, limit, on_ready, recover)
  local buf = api.nvim_win_get_buf(win)
  local top = vim.fn.line("w0", win) - 1
  local cursor = api.nvim_win_get_cursor(win)
  local crow, ccol = cursor[1] - 1, cursor[2]
  -- the float covers screen rows, not buffer rows: a closed fold is one row, a wrapped line several, and with
  -- 'smoothscroll' the topline may be partly scrolled off (skipcol)
  local view = api.nvim_win_call(win, vim.fn.winsaveview)
  local skip, fill = view.skipcol, view.topfill
  local function height(opts)
    opts.start_row = top
    -- start_vcol leaves out the virtual / diff filler lines above the topline: only `topfill` of them are shown
    opts.start_vcol = skip
    return api.nvim_win_text_height(win, opts)
  end
  ---@param row integer
  ---@return integer  screen row of `row`'s text (below its own filler lines), negative above the window
  local function pos(row)
    if row < top then
      return row - top
    end
    return fill + (row == top and 0 or height({ end_row = row, end_vcol = 0 }).all)
  end
  -- never cover the cursor line, neither with context rows nor with the separator line drawn below them
  if crow >= top then
    limit = math.min(limit, pos(crow) - (cfg.separator and 1 or 0))
  end
  if limit <= 0 then
    return require("slop.core.ts").has_parser(buf) and {} or nil, 0
  end
  if cfg.mode ~= "topline" then
    local cands, error_row = M.candidates(buf, crow, ccol, cfg.node_types, on_ready)
    if cands == false then
      return false, limit
    elseif not cands then
      return nil, 0
    end
    if win == api.nvim_get_current_win() and api.nvim_get_mode().mode:match("^[iR]") then
      if ccol > 0 and not include_indented(buf, crow, cands, cfg, on_ready) then
        return false, limit
      end
      if error_row and recover then
        recover(win, cands, error_row)
      end
    end
    for _, c in ipairs(cands) do
      -- a multi-line header the cursor is in shows only the rows above the cursor
      if c.row < crow then
        c.last = math.min(c.last, crow - 1)
      end
    end
    return M.pick(cands, top, limit, cfg, pos)
  end
  -- Topline mode can reveal one more header row per pass. Stop on a repeated height:
  -- the result is stable, or the float straddles the end of a scope and cycles.
  local h, groups, seen = 0, {}, {}
  while not seen[h] do
    seen[h] = true
    -- the first row below the float and its border (filler lines above the topline belong to it)
    local below = h + (cfg.separator and h > 0 and 1 or 0)
    local row = below < fill and top or height({ max_height = below - fill + 1 }).end_row
    local cands = M.candidates(buf, row, indent_col(buf, row), cfg.node_types, on_ready)
    if cands == false then
      return false, limit
    elseif not cands then
      return nil, 0
    end
    for _, c in ipairs(cands) do
      if c.row < row then
        c.last = math.min(c.last, row - 1)
      end
    end
    groups, h = M.pick(cands, top, limit, cfg, pos)
  end
  return groups, h
end

--- Enclosing context nodes of the cursor that start above the cursor row, innermost first (for go_to_context).
---@param win integer
---@param cfg table
---@return slop.context.Candidate[]?
function M.enclosing(win, cfg)
  local buf = api.nvim_win_get_buf(win)
  local cursor = api.nvim_win_get_cursor(win)
  local cands = M.candidates(buf, cursor[1] - 1, cursor[2], cfg.node_types)
  if not cands then
    return nil
  end
  local out = {}
  for i = #cands, 1, -1 do
    if cands[i].row < cursor[1] - 1 then
      out[#out + 1] = cands[i]
    end
  end
  return out
end

return M
