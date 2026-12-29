--- Treesitter helpers (native vim.treesitter only; every call degrades to nil/false without a parser).
--- OWNER: complete.
---
--- Scope detection is node-type based and language agnostic: a node whose type names a function / method / class
--- like construct (see M.kinds) is a scope; its header is the source text from the node start up to its body.
---@class slop.ts
local M = {}

local api = vim.api

---@class slop.ts.Scope
---@field node TSNode
---@field kind "function"|"method"|"class"|"block"|string
---@field type string                    treesitter node type
---@field name? string
---@field range slop.Range               0-based {srow, scol, erow, ecol}
---@field header string[]                signature line(s) of the scope

--- Node-type classification: first match wins. Patterns are matched against the full node type.
--- The built-in ones are anchored at both ends, <head><tail>: the head names the construct, the tail says that the
--- node DEFINES one. Prefixes alone ("^method", "^class", "^struct", "^enum_", "^function", "_function$") also
--- matched what only mentions one: Java's `method_invocation` (every call), Rust's `struct_expression`,
--- `enum_variant` and `function_modifiers`, C++'s `template_function` (a call target), CSS's `class_selector`.
---@type {[1]: string, [2]: string}[]
M.kinds = {}

---@param kind string
---@param heads string[]
---@param tails string[]
local function kinds(kind, heads, tails)
  for _, head in ipairs(heads) do
    for _, tail in ipairs(tails) do
      M.kinds[#M.kinds + 1] = { "^" .. head .. tail .. "$", kind }
    end
  end
end

kinds("method", { "method", "singleton_method" }, { "", "_declaration", "_definition", "_elem", "_spec" })
kinds("method", { "constructor", "compact_constructor" }, { "_declaration", "_definition" })
kinds("method", { "secondary_constructor" }, { "" })
kinds("function", {
  "function",
  "local_function",
  "generator_function",
  "arrow_function",
  "anonymous_function",
  "short_function",
  "protocol_function",
}, { "", "_declaration", "_definition", "_item", "_expression", "_statement", "_literal", "_clause" })
kinds("function", { "anonymous_function_creation_expression", "func_literal", "closure_expression", "def" }, { "" })
kinds("function", { "lambda" }, { "", "_expression", "_literal" })
kinds(
  "class",
  { "class", "abstract_class" },
  { "", "_declaration", "_definition", "_specifier", "_interface", "_implementation" }
)
kinds("class", { "struct", "interface" }, { "", "_declaration", "_definition", "_item", "_specifier" })
kinds("class", { "enum" }, { "_declaration", "_definition", "_item", "_specifier" })
kinds("class", { "namespace" }, { "_declaration", "_definition" })
kinds("class", { "impl_item", "trait_item", "object_declaration", "module", "type_declaration" }, { "" })

-- node types that look like scopes but aren't (calls, parameters, names, bodies)
local NOT_SCOPE = { "call", "parameter", "argument", "name", "identifier", "body", "type_identifier", "signature" }
-- parts of a scope's header or type references, matched against the end of the type: C `function_declarator`,
-- Lua `M:name` (`method_index_expression`), JS `class_heritage`, Go/TS `function_type`, struct fields
local NOT_SCOPE_SUFFIX = { "_declarator$", "_index_expression$", "_heritage$", "_type$", "_field$" }
-- per language: a definition's type in most grammars, a part of one here (Vim script: `function_declaration` is
-- the `Name(args)` of a `function_definition`)
local NOT_SCOPE_LANG = { vim = { function_declaration = true } }

--- Body-ish child node types (header stops where the body starts).
local BODY = {
  block = true,
  body = true,
  compound_statement = true,
  statement_block = true,
  declaration_list = true,
  field_declaration_list = true,
  class_body = true,
  interface_body = true,
  enum_body = true,
  function_body = true,
  do_block = true,
  suite = true,
}

---@param buf integer
---@return integer
local function bufnr(buf)
  return (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
end

--- Scope kind of a node type ("function" | "method" | "class"), nil when it is none.
---@param t string
---@param lang? string  parser language of the node (some types are a scope in one grammar and a part of one in another)
---@return string?
function M.classify(t, lang)
  if lang and NOT_SCOPE_LANG[lang] and NOT_SCOPE_LANG[lang][t] then
    return nil
  end
  for _, bad in ipairs(NOT_SCOPE) do
    if t:find(bad, 1, true) and not t:match("_definition$") and not t:match("_declaration$") then
      return nil
    end
  end
  for _, bad in ipairs(NOT_SCOPE_SUFFIX) do
    if t:match(bad) then
      return nil
    end
  end
  for _, k in ipairs(M.kinds) do
    if t:match(k[1]) then
      return k[2]
    end
  end
  return nil
end

-- Some parser installers register these aliases; a plain runtime with
-- the same parsers on 'runtimepath' may have no registration.
local aliases = { sh = "bash", zsh = "bash", javascriptreact = "javascript", typescriptreact = "tsx" }

--- Prefer the user's parser and any registered aliases before trying a fallback.
---@param buf integer
---@return vim.treesitter.LanguageTree?
function M.parser(buf)
  buf = bufnr(buf)
  if not api.nvim_buf_is_valid(buf) then
    return nil
  end
  local ok, parser = pcall(vim.treesitter.get_parser, buf, nil, { error = false })
  if not ok or not parser then
    local lang = aliases[vim.bo[buf].filetype]
    if not lang then
      return nil
    end
    ok, parser = pcall(vim.treesitter.get_parser, buf, lang, { error = false })
  end
  return ok and parser or nil
end

--- Parser language of a buffer, if a parser is available.
---@param buf integer
---@return string? lang
function M.lang(buf)
  local parser = M.parser(buf)
  return parser and parser:lang() or nil
end

---@param buf integer
---@return boolean
function M.has_parser(buf)
  return M.lang(buf) ~= nil
end

--- The rows to parse for a lookup at `row`: what the buffer's treesitter highlighter parses on every redraw
--- (w0-1 .. w$+1 of each window of the tabpage showing `buf`, highlighter.lua `_on_start`), plus `row` if none of
--- them shows it. A partial LanguageTree:parse() drops the injected regions outside its range (0.12, see
--- included_regions()): any other range (a single cell at the cursor, say) made the highlighter re-create and
--- re-parse every injected tree in view after each edit.
---@param buf integer
---@param row integer
---@return {[1]: integer, [2]: integer}[]  sorted by start row
function M.parse_ranges(buf, row)
  local ranges, shown = {}, false
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_buf(w) == buf then
      local first, last = vim.fn.line("w0", w) - 1, vim.fn.line("w$", w) + 1
      ranges[#ranges + 1] = { first, last }
      shown = shown or (row >= first and row <= last)
    end
  end
  if not shown then
    ranges[#ranges + 1] = { row, row + 1 }
  end
  table.sort(ranges, function(a, b)
    return a[1] < b[1]
  end)
  return ranges
end

--- Parser of `buf`, parsed: the root tree + the injections in view and at `row` only (a full parse re-parses
--- every injection of the buffer on each call).
---@param buf integer
---@param row integer
---@return vim.treesitter.LanguageTree?
local function parse(buf, row)
  local parser = M.parser(buf)
  if not parser then
    return nil
  end
  local pok = pcall(parser.parse, parser, M.parse_ranges(buf, row))
  if not pok then
    return nil
  end
  return parser
end

---@param buf integer
---@param pos? {[1]: integer, [2]: integer}
---@return integer row, integer col
local function position(buf, pos)
  if pos then
    return pos[1], pos[2]
  end
  local win = api.nvim_get_current_win()
  if api.nvim_win_get_buf(win) == buf then
    local c = api.nvim_win_get_cursor(win)
    return c[1] - 1, c[2]
  end
  return 0, 0
end

--- Smallest named node at (row, col) in every language tree containing the position, innermost tree first: a node
--- of an injected tree (a `vim.cmd` string, a comment, a markdown code block) has no parent in the outer tree.
---@param buf integer
---@param row integer
---@param col integer
---@return {[1]: TSNode, [2]: string}[]  node and the language of its tree
local function nodes_at(buf, row, col)
  local parser = parse(buf, row)
  if not parser then
    return {}
  end
  local range = { row, col, row, col }
  local ok, tree = pcall(parser.language_for_range, parser, range)
  tree = ok and tree or parser
  local out = {}
  while tree do
    local nok, node = pcall(tree.named_node_for_range, tree, range, { ignore_injections = true })
    if nok and node then
      out[#out + 1] = { node, tree:lang() }
    end
    tree = tree:parent()
  end
  return out
end

local function node_name(node, buf)
  local ok, names = pcall(node.field, node, "name")
  local n = ok and names and names[1]
  if not n then
    for child in node:iter_children() do
      if child:named() and (child:type() == "identifier" or child:type():match("name$")) then
        n = child
        break
      end
    end
  end
  if n then
    local tok, text = pcall(vim.treesitter.get_node_text, n, buf)
    if tok and text and text ~= "" then
      return (text:gsub("\n.*", ""))
    end
  end
  return nil
end

local MAX_HEADER = 6

--- Body node of a scope (field "body", else a body-ish child).
---@param node TSNode
---@return TSNode?
local function body_of(node)
  local ok, b = pcall(node.field, node, "body")
  local body = ok and b and b[1] or nil
  if not body then
    for child in node:iter_children() do
      if BODY[child:type()] then
        return child
      end
    end
  end
  return body
end

local function header(node, buf)
  local srow = node:range()
  local body = body_of(node)
  local last = srow
  if body then
    local brow, bcol = body:range()
    if brow > srow then
      local l = api.nvim_buf_get_lines(buf, brow, brow + 1, false)[1] or ""
      -- the body's first row belongs to the header when the signature ends on it (`      int b) {`) or when it
      -- is just "{"
      if l:sub(1, bcol):find("%S") or l:match("^%s*[{:]%s*$") then
        last = brow
      else
        last = brow - 1
      end
    end
  end
  last = math.min(last, srow + MAX_HEADER - 1)
  return api.nvim_buf_get_lines(buf, srow, last + 1, false)
end

local function make_scope(node, kind, buf)
  local srow, scol, erow, ecol = node:range()
  return {
    node = node,
    kind = kind,
    type = node:type(),
    name = node_name(node, buf),
    range = { srow, scol, erow, ecol },
    header = header(node, buf),
  }
end

--- All enclosing scopes, outermost first.
---@param buf integer
---@param pos? {[1]: integer, [2]: integer}  0-based {row, col}; default cursor
---@param opts? {kinds?: string[]}
---@return slop.ts.Scope[]
function M.scopes(buf, pos, opts)
  buf = bufnr(buf)
  if not api.nvim_buf_is_valid(buf) then
    return {}
  end
  local row, col = position(buf, pos)
  local out = {}
  local want = opts and opts.kinds
  for _, at in ipairs(nodes_at(buf, row, col)) do
    local node, lang = at[1], at[2]
    local found = {}
    while node do
      local parent = node:parent()
      local t = node:type()
      -- the root (the whole file) is no scope: Python's root `module` would be classified like a Ruby module
      local kind = parent and M.classify(t, lang)
      -- C/C++ `struct foo` / `enum bar` without a body is a type reference, not a scope
      if kind and (not want or vim.tbl_contains(want, kind)) and (not t:match("_specifier$") or body_of(node)) then
        table.insert(found, 1, make_scope(node, kind, buf))
      end
      node = parent
    end
    out = vim.list_extend(found, out) -- trees come innermost first: the outer tree's scopes go before
  end
  return out
end

--- Smallest enclosing function/class-like scope at `pos` (0-based {row, col}; default cursor).
---@param buf integer
---@param pos? {[1]: integer, [2]: integer}
---@param opts? {kinds?: string[]}
---@return slop.ts.Scope?
function M.scope(buf, pos, opts)
  local all = M.scopes(buf, pos, opts)
  return all[#all]
end

-- Empty block detection ----------------------------------------------------------------------------

local OPENERS = {
  "{",
  "%(",
  "%[",
  ":",
  "%f[%w]then",
  "%f[%w]do",
  "%f[%w]else",
  "=>",
  "->",
  "%f[%w]begin",
  "%f[%w]function[%w_%.:%s]*%b()",
}

---@param line string
---@return boolean
function M.opens_block(line)
  line = line:gsub("%s+$", "")
  for _, o in ipairs(OPENERS) do
    if line:match(o .. "$") then
      return true
    end
  end
  return false
end

local function indent_of(line)
  return vim.fn.strdisplaywidth(line:match("^%s*") or "")
end

--- Is `pos` inside an empty block body (multi-line completion hint)?
--- True when the cursor sits on a blank line (or at the end of a line that opens a block) right after a block opener
--- and the next non-blank line is not indented deeper than the opener (i.e. the body is still empty):
---   `def f():⏎  █`, `function f()⏎  █⏎end`, `if (x) {█}`. Language agnostic (indentation based).
---@param buf integer
---@param pos? {[1]: integer, [2]: integer}
---@return boolean
function M.in_empty_block(buf, pos)
  buf = bufnr(buf)
  if not api.nvim_buf_is_valid(buf) then
    return false
  end
  local row, col = position(buf, pos)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local cur = lines[row + 1] or ""
  local before, after = cur:sub(1, col), cur:sub(col + 1)
  if after:match("%S") and not after:match("^%s*[%)%]}]+[;,]?%s*$") then
    return false
  end
  local blank = not before:match("%S")
  local opener
  if blank then
    local prow = row - 1
    while prow >= 0 and not lines[prow + 1]:match("%S") do
      prow = prow - 1
    end
    if prow < 0 then
      return false
    end
    opener = lines[prow + 1]
  else
    opener = before
    if after:match("%S") then
      return M.opens_block(before) -- `{█}`
    end
  end
  if not M.opens_block(opener) then
    return false
  end
  local nrow = row + 1
  while nrow < #lines and not lines[nrow + 1]:match("%S") do
    nrow = nrow + 1
  end
  local next_line = lines[nrow + 1]
  return next_line == nil or indent_of(next_line) <= indent_of(opener)
end

return M
