--- doc: find the documentable node at the cursor and its existing doc comment (treesitter).
---@class slop.doc.target
local M = {}

local api = vim.api

---@class slop.doc.Target
---@field buf integer
---@field kind slop.doc.Kind
---@field type string                       treesitter node type of the documented node
---@field lang string                       parser language
---@field filetype string                   filetype of the item's code (differs from the buffer's for embedded code)
---@field name? string                      name of the item, when the grammar has one
---@field signature string                  first line of the item (trimmed)
---@field pos {[1]: integer, [2]: integer}   start of the matched node (for re-resolving after a review moves)
---@field rows {[1]: integer, [2]: integer} 0-based rows of the item (attributes/decorators included), end inclusive
---@field range {[1]: integer, [2]: integer} 0-based rows [s, e) the doc replaces; s == e inserts
---@field indent string                     indentation of the doc lines
---@field doc string[]                      existing doc comment / docstring lines (empty: none)
---@field docstring boolean                 python: the doc is a docstring inside the body

-- filetype of code embedded in another language, when vim.treesitter.language.get_filetypes() has no better name
local LANG_FT = { tsx = "typescriptreact" }

local function line(buf, row)
  return api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function indent_of(s)
  return s:match("^%s*") or ""
end

local function is_comment(node)
  return node:type():find("comment", 1, true) ~= nil
end

--- Does any of `lines` (trimmed) match one of the Lua patterns?
---@param lines string[]
---@param pats string[]
---@return boolean
local function matches(lines, pats)
  for _, l in ipairs(lines) do
    local t = vim.trim(l)
    for _, pat in ipairs(pats) do
      if t:match(pat) then
        return true
      end
    end
  end
  return false
end

--- Last row a node covers (an end at column 0 belongs to the previous row).
---@param node TSNode
---@return integer
local function last_row(node)
  local srow, _, erow, ecol = node:range()
  if ecol == 0 and erow > srow then
    return erow - 1
  end
  return erow
end

-- `#[inline] // detail` and `@Decorator() // detail` are a single header row.
local function attribute(node, attrs)
  if attrs[node:type()] then
    return node
  end
  if next(attrs) and is_comment(node) then
    local prev = node:prev_named_sibling()
    if prev and attrs[prev:type()] and last_row(prev) == node:range() then
      return prev
    end
  end
end

--- Node text name (field `name`), single line.
---@param node TSNode
---@param buf integer
---@return string?
local function name_of(node, buf)
  local n
  -- `property`: JS/TS class fields (`static f = () => {}`)
  for _, f in ipairs({ "name", "key", "left", "property" }) do
    local ok, names = pcall(node.field, node, f)
    n = n or (ok and names and names[1]) or nil
  end
  if not n and node:type() == "assignment_statement" then
    n = node:named_child(0) -- lua variable_list
  end
  if not n then
    local declarator = require("slop.modules.doc.langs").declarator
    n = declarator(node)
    -- C: declarator chain down to the identifier
    while n and not n:type():match("identifier$") and n:type() ~= "destructor_name" do
      n = declarator(n)
    end
  end
  if not n then
    return nil
  end
  local tok, text = pcall(vim.treesitter.get_node_text, n, buf)
  if tok and text and text ~= "" then
    return (text:gsub("\n.*", ""))
  end
  return nil
end

--- Name of an item whose name is a field of its head child, for languages without a table (Vim script:
--- function_definition > function_declaration > name).
---@param node TSNode
---@param buf integer
---@return string?
local function head_name(node, buf)
  local seen = 0
  for child in node:iter_children() do
    if child:named() then
      local name = name_of(child, buf)
      if name then
        return name
      end
      seen = seen + 1
      if seen >= 2 then
        break -- the head comes first (after a `!`): never a name out of the body
      end
    end
  end
  return nil
end

--- The comment node at (row, col), if that position is in a comment (lua: comment > comment_content).
---@param tree vim.treesitter.LanguageTree
---@param row integer
---@param col integer
---@return TSNode?
local function comment_at(tree, row, col)
  local ok, node = pcall(tree.named_node_for_range, tree, { row, col, row, col }, { ignore_injections = true })
  if not ok or not node or not is_comment(node) then
    return nil
  end
  while node:parent() and is_comment(node:parent()) do
    node = node:parent()
  end
  return node
end

--- Column of the last character of code on `row`: trailing blanks, `;` / `,` and comments that start after code
--- on this row are left out (`local M = {} -- the module` ends at the `}`). -1 when the row has no code.
---@param buf integer
---@param tree vim.treesitter.LanguageTree
---@param row integer
---@return integer
local function code_end(buf, tree, row)
  local l = line(buf, row)
  local e = #(l:gsub("[%s;,]+$", ""))
  while e > 0 do
    local c = comment_at(tree, row, e - 1)
    local srow, scol
    if c then
      srow, scol = c:range()
    end
    if not c or srow ~= row then
      break -- code, or the end of a comment that started on an earlier row
    end
    e = #(l:sub(1, scol):gsub("[%s;,]+$", ""))
  end
  return e - 1
end

--- Probe position: first non-blank column; on a comment directly above an item, the item below it.
---@param buf integer
---@param tree vim.treesitter.LanguageTree
---@param row integer
---@param col integer
---@return integer row, integer col
local function probe(buf, tree, row, col)
  local l = line(buf, row)
  col = math.max(col, #indent_of(l))
  local last = l:sub(1, col + 1):match("^.*()%S") or #l
  if col >= last and last > 0 then
    col = last - 1 -- blanks after a block comment or decorator still belong to it
  end
  local ok, node = pcall(tree.named_node_for_range, tree, { row, col, row, col }, { ignore_injections = true })
  if not ok or not node then
    return row, col
  end
  local lang = require("slop.modules.doc.langs").langs[tree:lang()] or {}
  local attrs = lang.attrs or {}
  -- A decorator's arguments, including comments, may be several rows below its opening line.
  local comment
  while node and not attrs[node:type()] do
    if is_comment(node) then
      comment = node -- outermost comment (lua: comment > comment_content)
    end
    node = node:parent()
  end
  node = node or (comment and (attribute(comment, attrs) or comment))
  if not node then
    return row, col
  end
  if is_comment(node) then
    -- a comment after code (`int a(void); // first`) belongs to its line, not to the item below it: the cursor
    -- on it means the code in front of it
    local srow, scol = node:range()
    if scol ~= #indent_of(line(buf, srow)) then
      return row, srow == row and math.max(code_end(buf, tree, row), 0) or col
    end
  end
  local cur = node
  local nxt = cur:next_named_sibling()
  while nxt and (is_comment(nxt) or attrs[nxt:type()]) and nxt:range() <= last_row(cur) + 1 do
    cur = nxt
    nxt = cur:next_named_sibling()
  end
  if nxt and nxt:range() <= last_row(cur) + 1 then
    local srow, scol = nxt:range()
    return srow, scol
  end
  return row, col
end

--- The value of a declaration node: its last named child (`const f = <value>`, `key: <value>`, `M.f = <value>`).
---@param node TSNode
---@return TSNode?
local function value_of(node)
  local n = node:named_child_count()
  return n > 0 and node:named_child(n - 1) or nil
end

--- Climb same-row wrappers (export, declarations) and any-row wrappers (decorators, templates). A declaration is
--- also climbed from its value when that starts on a later row (`const f =⏎  (a) => ...`).
---@param node TSNode
---@param lang slop.doc.Lang
---@return TSNode
local function anchor_of(node, lang)
  local anchor = node
  local wrap, any, value = lang.wrap or {}, lang.wrap_any or {}, lang.value or {}
  while true do
    local p = anchor:parent()
    if not p then
      break
    end
    local pt = p:type()
    local same_row = p:range() == anchor:range()
    if not same_row and wrap[pt] and value[pt] then
      local v = value_of(p)
      same_row = v ~= nil and v:id() == anchor:id()
    end
    if (wrap[pt] and same_row) or any[pt] then
      anchor = p
    else
      break
    end
  end
  return anchor
end

--- Does `node` count as an item of `kind` (nil: any) in `lang`? Returns its kind.
---@param node TSNode
---@param lang slop.doc.Lang?
---@param kind? slop.doc.Kind
---@param lname? string  parser language (for the fallback classification)
---@param buf integer
---@return slop.doc.Kind?
local function match(node, lang, kind, lname, buf)
  local langs = require("slop.modules.doc.langs")
  local t = node:type()
  local k
  if not lang then
    k = langs.fallback_kind(t, lname)
    if kind and k ~= kind then
      return nil
    end
    return k
  end
  if kind then
    k = vim.tbl_contains(lang[kind], t) and kind or nil
  else
    k = langs.kind_of(lang, t)
  end
  if not k then
    return nil
  end
  local check = lang.check and lang.check[t]
  if check then
    local ok, res = pcall(check, node, buf)
    if not ok or not res then
      return nil
    end
  end
  return k
end

-- Python also accepts ("a" "b") as a docstring. A tuple, bytes or a formatted expression is code.
local function constant_string(node, buf)
  if node:type() == "string" then
    local row, col = node:range()
    return line(buf, row):sub(col + 1):match("^[rRuU]?[\"']") ~= nil
  end
  if node:type() ~= "parenthesized_expression" and node:type() ~= "concatenated_string" then
    return false
  end
  local found = false
  for child in node:iter_children() do
    if child:named() and not is_comment(child) then
      if not constant_string(child, buf) then
        return false
      end
      found = true
    end
  end
  return found
end

--- Python docstring: the body's leading string statement, or where a new one goes.
---@param node TSNode
---@param buf integer
---@return {[1]: integer, [2]: integer}? range, string indent, string[] doc, string? err
local function docstring(node, buf)
  local ok, b = pcall(node.field, node, "body")
  local body = ok and b and b[1] or nil
  if not body then
    return nil, "", {}, "definition without a body"
  end
  local brow, bcol = body:range()
  if brow <= node:range() or line(buf, brow):sub(1, bcol):find("%S") then
    return nil, "", {}, "one-line definitions are not supported (put the body on its own line)"
  end
  local first
  for child in body:iter_children() do
    if child:named() and not is_comment(child) then
      first = child
      break
    end
  end
  local indent = indent_of(line(buf, brow))
  -- Count punctuation too: `"text",` is a tuple with only one named child.
  if first and first:type() == "expression_statement" and first:child_count() == 1 then
    local s = first:named_child(0)
    if s and constant_string(s, buf) then
      -- A following `; return x` is a sibling, outside the statement but inside a whole-line diff.
      local sr, sc, er, ec = first:range()
      if first:has_error() or line(buf, sr):sub(1, sc):find("%S") or line(buf, er):sub(ec + 1):find("%S") then
        return nil, "", {}, "put the Python docstring on its own lines before updating it"
      end
      return { sr, er + 1 }, indent, api.nvim_buf_get_lines(buf, sr, er + 1, false)
    end
  end
  return { brow, brow }, indent, {}
end

-- Comments before the first statement of a Lua block are siblings of the block. The same holds for
-- a nested C/C++ type wrapped in a field_declaration. Never climb over an enclosing header or brace.
local function previous(node)
  while node do
    local prev = node:prev_named_sibling()
    if prev then
      return prev
    end
    local parent = node:parent()
    if not parent then
      break
    end
    local row, col = node:range()
    local pr, pc = parent:range()
    if row ~= pr or col ~= pc then
      break
    end
    node = parent
  end
end

--- A tool directive on its own line (`// eslint-disable-next-line`, `//go:noinline`, `---@diagnostic ...`): it
--- belongs to the item below it, so the doc goes above it and never replaces it.
---@param node TSNode
---@param buf integer
---@param syntax? slop.doc.Syntax
---@return boolean
local function is_directive(node, buf, syntax)
  if not (syntax and syntax.directives and is_comment(node)) then
    return false
  end
  local srow, scol = node:range()
  local text = line(buf, srow)
  return scol == #indent_of(text) and matches({ text }, syntax.directives)
end

--- Comment lines directly above row `s` (contiguous comment siblings of `node`, each on its own line).
---@param node TSNode  the first node of the item (an attribute or the anchor)
---@param buf integer
---@param syntax? slop.doc.Syntax
---@return integer start  == s when there is no doc comment
local function doc_above(node, buf, syntax)
  local langs = require("slop.modules.doc.langs")
  local s = node:range()
  local skip = syntax and syntax.skip or {}
  -- the comments directly above, nearest first
  local run = {} ---@type {row: integer, text: string, license: boolean}[]
  local top = s
  local prev = previous(node)
  while prev and is_comment(prev) do
    local srow, scol, erow, ecol = prev:range()
    local attached = last_row(prev) == top - 1 -- Rust `///` nodes include their terminating newline
    local text = line(buf, srow)
    local own_line = scol == #indent_of(text) and (ecol == 0 or not line(buf, erow):sub(ecol + 1):find("%S"))
    -- a directive above the doc (`-- stylua: ignore`, `// clang-format off`, `//go:generate ...`) is no part of
    -- it either: the model would be handed it as doc text, and the new doc would replace it
    if not attached or not own_line or matches({ text }, skip) or is_directive(prev, buf, syntax) then
      break
    end
    local lines = api.nvim_buf_get_lines(buf, srow, top, false)
    if syntax and syntax.detached and syntax.detached(lines) then
      break
    end
    run[#run + 1] = {
      row = srow,
      text = text,
      license = matches(lines, langs.license),
    }
    top = srow
    prev = previous(prev)
  end
  for i, c in ipairs(run) do
    if c.license then
      -- A license header is often several comments (`// Copyright ...`, `// Licensed under ...`, `// See ...`):
      -- the plain comments under the license line continue it. Only a comment in doc style (`/** */` under
      -- `// SPDX-...`, `---` under `-- Copyright`) starts the item's doc.
      local style = langs.doc_leader(c.text)
      local first = i -- nearest comment that still is license
      while first > 1 do
        local below, block = langs.doc_leader(run[first - 1].text)
        if below and (block or below ~= style) then
          break
        end
        first = first - 1
      end
      return first > 1 and run[first - 1].row or s
    end
  end
  return #run > 0 and run[#run].row or s
end

---@param node TSNode
---@return integer
local function span(node)
  local srow, _, erow = node:range()
  return erow - srow
end

--- Innermost documentable ancestor of the node at (row, col).
---@param tree vim.treesitter.LanguageTree
---@param row integer
---@param col integer
---@param lang? slop.doc.Lang
---@param kind? slop.doc.Kind
---@return TSNode? node, TSNode? anchor, slop.doc.Kind? kind
local function search(tree, row, col, lang, kind)
  local ok, node = pcall(tree.named_node_for_range, tree, { row, col, row, col }, { ignore_injections = true })
  if not ok then
    return nil
  end
  local lname = tree:lang()
  local function try(n)
    local k = match(n, lang, kind, lname, tree:source())
    if k then
      local anchor = lang and anchor_of(n, lang) or n
      local anon = lang and lang.anon and lang.anon[n:type()]
      if not anon or (anchor ~= n and lang.decl and lang.decl[anchor:type()]) then
        return n, anchor, k
      end
    end
    -- On a header, descend through stacked wrappers (`template` then `friend`), never into a body
    -- or the declaration list of a braced `extern "C"` block.
    if lang and lang.wrap_any and lang.wrap_any[n:type()] then
      for child in n:iter_children() do
        if child:named() then
          local item, anchor, child_kind = try(child)
          if item then
            return item, anchor, child_kind
          end
        end
      end
    end
  end
  while node do
    local n, anchor, k = try(node)
    if n then
      return n, anchor, k
    end
    -- on the head of a declaration whose value starts on a later row (`const f =⏎  (a) => ...`): that value
    if lang and lang.value and lang.value[node:type()] then
      local v = value_of(node)
      while v and v:range() > row do
        n, anchor, k = try(v)
        if n then
          return n, anchor, k
        end
        -- (lua: the value sits in an expression_list)
        v = lang.wrap and lang.wrap[v:type()] and value_of(v) or nil
      end
    end
    node = node:parent()
  end
  return nil
end

--- The documentable item at (row, col) in one language tree: nil, nil when there is none.
---@param buf integer
---@param tree vim.treesitter.LanguageTree
---@param row integer
---@param col integer
---@param kind? slop.doc.Kind
---@param ft string  filetype of the tree's code
---@return slop.doc.Target? target, string? err, TSNode? node
local function find_in(buf, tree, row, col, kind, ft)
  local lname = tree:lang()
  local lang = require("slop.modules.doc.langs").langs[lname]
  row, col = probe(buf, tree, row, col)
  -- probe at the cursor column and at the end of the line's code (`local M = {} -- the module` with the cursor
  -- on `local`); both results contain the cursor row, the innermost one wins
  local best, best_node
  local eol = code_end(buf, tree, row)
  for _, c in ipairs({ col, math.max(eol, 0) }) do
    local node, anchor, k = search(tree, row, c, lang, kind)
    if node and (not best_node or span(anchor) < span(best_node[2])) then
      best, best_node = k, { node, anchor }
    end
  end
  if best_node then
    local target, err = M.build(buf, best_node[1], best_node[2], best, lname, lang, ft)
    return target, err, best_node[1]
  end
  return nil, nil
end

--- Find the documentable item at `pos` (0-based {row, col}; default cursor) of `kind` (nil: innermost of any).
---@param buf? integer
---@param pos? {[1]: integer, [2]: integer}
---@param kind? slop.doc.Kind
---@return slop.doc.Target? target, string? err, TSNode? node  node for synchronous signature checks only
function M.find(buf, pos, kind)
  buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
  if type(buf) ~= "number" or not api.nvim_buf_is_valid(buf) then
    return nil, ("invalid buffer %s"):format(tostring(buf))
  end
  if kind ~= nil and kind ~= "func" and kind ~= "class" and kind ~= "type" then
    return nil, ("unknown kind %s (func, class or type)"):format(vim.inspect(kind))
  end
  local ft = vim.bo[buf].filetype
  local parser = require("slop.core.ts").parser(buf)
  if not parser then
    return nil, ("no treesitter parser for filetype '%s'"):format(ft)
  end
  local row, col
  if pos then
    row, col = pos[1], pos[2]
  elseif api.nvim_win_get_buf(0) == buf then
    local c = api.nvim_win_get_cursor(0)
    row, col = c[1] - 1, c[2]
  else
    row, col = 0, 0
  end
  local pcol = math.max(col, #indent_of(line(buf, row)))
  -- the root tree plus the injections in view and at the cursor (a full parse would parse every injection of the
  -- buffer; only the cell at the cursor made the highlighter lose the injected trees it had, see ts.parse_ranges)
  if not pcall(parser.parse, parser, require("slop.core.ts").parse_ranges(buf, row)) then
    return nil, "treesitter parse failed"
  end
  -- code embedded in another language (a <script> of a svelte/vue/html file, a markdown code block) is searched in
  -- its own tree first, then in the trees around it (a function around a string of injected code). Only languages
  -- with a node table: the generic classification must not find "items" in injected doc comments or patterns
  local langs = require("slop.modules.doc.langs").langs
  local lok, tree = pcall(parser.language_for_range, parser, { row, pcol, row, pcol })
  tree = lok and tree or parser
  while tree do
    local lname = tree:lang()
    if tree == parser or langs[lname] then
      local tft = tree == parser and ft or (LANG_FT[lname] or vim.treesitter.language.get_filetypes(lname)[1] or lname)
      local t, err, node = find_in(buf, tree, row, col, kind, tft)
      if t or err then
        return t, err, node
      end
    end
    tree = tree:parent()
  end
  local what = kind and ({ func = "function", class = "class", type = "type" })[kind] or "documentable item"
  return nil, ("no %s at the cursor"):format(what)
end

--- Target for a matched node.
---@param buf integer
---@param node TSNode
---@param anchor TSNode
---@param kind slop.doc.Kind
---@param lname string
---@param lang? slop.doc.Lang
---@param ft? string  filetype of the item's code (default: the buffer's)
---@return slop.doc.Target? target, string? err
function M.build(buf, node, anchor, kind, lname, lang, ft)
  local langs = require("slop.modules.doc.langs")
  ft = ft or vim.bo[buf].filetype
  local syntax = langs.syntax_for(ft, langs.commentstring(buf, ft))
  local first = anchor
  local attrs = lang and lang.attrs or {}
  local prev = previous(first)
  -- attributes (`#[derive]`) and tool directives directly above belong to the item: the doc goes above them
  while prev and last_row(prev) >= first:range() - 1 do
    local header = attribute(prev, attrs) or (is_directive(prev, buf, syntax) and prev)
    if not header then
      break
    end
    first = header
    prev = previous(first)
  end
  local srow = first:range()
  local erow = last_row(anchor)
  local name = name_of(node, buf)
  local p = node:parent()
  while not name and p and anchor:child_with_descendant(p) do
    name = name_of(p, buf)
    p = p:parent()
  end
  if not name and anchor ~= node then
    name = name_of(anchor, buf)
  end
  if not name and not lang then
    name = head_name(node, buf)
  end
  local row, col = node:range()
  local target = {
    buf = buf,
    kind = kind,
    type = node:type(),
    lang = lname,
    filetype = ft,
    name = name,
    pos = { row, col },
    signature = vim.trim(line(buf, anchor:range())),
    rows = { srow, erow },
    docstring = false,
    doc = {},
  }
  if lang and lang.docstring then
    local range, indent, doc, err = docstring(node, buf)
    if not range then
      return nil, err
    end
    target.docstring = true
    target.range, target.indent, target.doc = range, indent, doc
    return target
  end
  local ds = doc_above(first, buf, syntax)
  target.indent = indent_of(line(buf, srow))
  target.range = { ds, srow }
  target.doc = ds < srow and api.nvim_buf_get_lines(buf, ds, srow, false) or {}
  return target
end

return M
