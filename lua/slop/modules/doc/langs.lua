--- doc: per-language tables (treesitter node types per kind, anchoring rules) and comment syntax.
---
--- Keys are treesitter parser languages (vim.treesitter.language.get_lang / core.ts.lang), not filetypes.
---@class slop.doc.langs
local M = {}

---@alias slop.doc.Kind "func"|"class"|"type"

---@class slop.doc.Lang
---@field func string[]                      node types documented as functions/methods
---@field class string[]                     classes, structs, impls, traits, modules
---@field type string[]                      types, interfaces, enums, typedefs, aliases
---@field anon? table<string, true>          documentable only when anchored at a `decl` node (a declaration value)
---@field decl? table<string, true>          anchors that make an anonymous node documentable
---@field wrap? table<string, true>          parents climbed to the anchor when they start on the node's row
---@field value? table<string, true>         `wrap` parents also climbed from their value (last named child) when it
---                                          starts on a later row: `const f =⏎  (a) => ...`
---@field wrap_any? table<string, true>      parents climbed on any row (decorators, templates)
---@field attrs? table<string, true>         preceding sibling node types that belong to the item (#[derive])
---@field check? table<string, fun(node: TSNode, buf: integer): boolean>  extra test for a node type
---@field docstring? boolean                 the doc lives inside the body (python)

local function set(list)
  local out = {}
  for _, v in ipairs(list) do
    out[v] = true
  end
  return out
end

--- Does `node` have a child (field `body`, or a named child of one of `types`)?
---@param node TSNode
---@param types string[]
---@return boolean
local function has_child(node, types)
  local ok, b = pcall(node.field, node, "body")
  if ok and b and b[1] then
    return true
  end
  for child in node:iter_children() do
    if vim.tbl_contains(types, child:type()) then
      return true
    end
  end
  return false
end

-- C++ parses `Guard lock(mu);` as a prototype with an unnamed parameter of type `mu`.
-- In a block, prefer the enclosing function for this ambiguous form. Constructors and
-- class/namespace declarations are outside this context.
local function local_construction(node, decl, buf)
  local parent = node:parent()
  -- Case labels and preprocessing branches don't create a declaration scope.
  while parent do
    local kind = parent:type()
    if kind ~= "case_statement" and kind ~= "labeled_statement" and not kind:match("^preproc_") then
      break
    end
    parent = parent:parent()
  end
  if not parent or parent:type() ~= "compound_statement" then
    return false
  end
  for child in node:iter_children() do
    if child:type() == "storage_class_specifier" or child:type() == "primitive_type" then
      local text = vim.treesitter.get_node_text(child, buf)
      if text == "extern" or text == "void" then
        return false
      end
    end
  end
  local ambiguous = false
  for param in decl:field("parameters")[1]:iter_children() do
    if param:named() and param:type() ~= "comment" then
      -- `lock(mu, std::defer_lock)` has one bare name and one qualified name.
      if param:type() ~= "parameter_declaration" then
        return false
      end
      local arg = param:child(0)
      if not arg or (arg:type() ~= "type_identifier" and arg:type() ~= "qualified_identifier") then
        return false
      end
      -- `argv[1]` can parse as an unnamed array parameter; expressions such
      -- as `a * b` and `a && b` can parse as pointer/reference parameters.
      -- Without symbol information these have the same tree. Prefer the
      -- surrounding function, but keep unambiguous forms such as T arg[1].
      local suffix = param:child(1)
      if suffix then
        local kind = suffix:type()
        local binary = (kind == "pointer_declarator" or kind == "reference_declarator")
          and suffix:named_child_count() == 1
          and suffix:named_child(0):type() == "identifier"
        if param:child_count() ~= 2 or (kind ~= "abstract_array_declarator" and not binary) then
          return false
        end
      end
      ambiguous = true
    end
  end
  return ambiguous
end

--- C++ reference_declarator can hold its child without a `declarator` field.
--- Use the same path for prototype detection and for recovering its name.
function M.declarator(node)
  local ok, fields = pcall(node.field, node, "declarator")
  if ok and fields and fields[1] then
    return fields[1]
  end
  if node:type() == "reference_declarator" then
    for child in node:iter_children() do
      if child:named() and child:type() ~= "comment" then
        return child
      end
    end
  end
end

--- C/C++ declaration whose declarator (through pointers/references) is a function: a prototype.
---@param node TSNode
---@param buf integer
---@param cpp? boolean
---@return boolean
local function is_prototype(node, buf, cpp)
  local decl = M.declarator(node)
  while decl do
    local t = decl:type()
    if t == "function_declarator" then
      return not cpp or not local_construction(node, decl, buf)
    end
    if t ~= "pointer_declarator" and t ~= "reference_declarator" then
      return false
    end
    decl = M.declarator(decl)
  end
  return false
end

local C_BODY = { "field_declaration_list", "enumerator_list" }
local function c_body(node)
  return has_child(node, C_BODY)
end

local JS_WRAP = set({
  "export_statement",
  "lexical_declaration",
  "variable_declaration",
  "variable_declarator",
  "pair",
  "field_definition",
  "public_field_definition",
  "assignment_expression",
  "expression_statement",
  "ambient_declaration",
})
-- declarations whose value may start on the line after the `=` / `:` (prettier breaks long and curried arrows so)
local JS_VALUE = set({
  "variable_declarator",
  "assignment_expression",
  "pair",
  "field_definition",
  "public_field_definition",
})
local JS_ANON = set({ "arrow_function", "function_expression", "function", "class", "generator_function" })
local JS_DECL = set({
  "export_statement",
  "lexical_declaration",
  "variable_declaration",
  "pair",
  "field_definition",
  "public_field_definition",
  "expression_statement",
})

local js = {
  func = {
    "function_declaration",
    "generator_function_declaration",
    "method_definition",
    "function_expression",
    "function",
    "arrow_function",
    "generator_function",
  },
  class = { "class_declaration", "class" },
  type = {},
  anon = JS_ANON,
  decl = JS_DECL,
  wrap = JS_WRAP,
  value = JS_VALUE,
  -- `@Component({...})` above `export class X`: the decorators belong to the export statement, which then starts
  -- rows above the class
  wrap_any = set({ "export_statement", "parenthesized_expression" }),
}

local ts = vim.tbl_extend("force", js, {
  func = vim.list_extend(vim.deepcopy(js.func), {
    "function_signature",
    "method_signature",
    "abstract_method_signature",
  }),
  class = { "class_declaration", "abstract_class_declaration", "class" },
  type = { "interface_declaration", "type_alias_declaration", "enum_declaration" },
  wrap_any = vim.tbl_extend("force", js.wrap_any, { as_expression = true, satisfies_expression = true }),
  -- the decorators of a class member are its preceding siblings in the class body (in JS they are its children)
  attrs = set({ "decorator" }),
})
---@cast ts slop.doc.Lang

local c = {
  func = { "function_definition", "declaration" },
  class = { "struct_specifier", "union_specifier" },
  type = { "enum_specifier", "type_definition" },
  wrap = set({ "type_definition", "declaration" }),
  check = {
    declaration = is_prototype,
    struct_specifier = c_body,
    union_specifier = c_body,
    enum_specifier = c_body,
  },
}

local cpp = vim.tbl_extend("force", c, {
  func = { "function_definition", "declaration", "field_declaration" },
  class = { "class_specifier", "struct_specifier", "union_specifier" },
  type = { "enum_specifier", "type_definition", "alias_declaration", "concept_definition" },
  wrap = set({ "type_definition", "declaration" }),
  -- A braced `extern "C" { ... }` has a declaration_list between the wrapper and its members.
  wrap_any = set({ "template_declaration", "friend_declaration", "linkage_specification" }),
  check = vim.tbl_extend("force", c.check, {
    declaration = function(node, buf)
      return is_prototype(node, buf, true)
    end,
    field_declaration = is_prototype,
    class_specifier = c_body,
  }),
})
---@cast cpp slop.doc.Lang

---@type table<string, slop.doc.Lang>
M.langs = {
  lua = {
    func = { "function_declaration", "function_definition" },
    class = { "table_constructor" },
    type = {},
    anon = set({ "function_definition", "table_constructor" }),
    decl = set({ "assignment_statement", "variable_declaration", "field" }),
    wrap = set({ "expression_list", "assignment_statement", "variable_declaration", "field" }),
    wrap_any = set({ "parenthesized_expression" }),
    value = set({ "assignment_statement", "field" }),
    check = {
      -- a table is a "class" only when assigned to a variable, not as a field value
      table_constructor = function(node)
        local p = node:parent()
        while p and p:type() == "parenthesized_expression" do
          p = p:parent()
        end
        return p ~= nil and p:type() == "expression_list"
      end,
    },
  },
  python = {
    func = { "function_definition" },
    class = { "class_definition" },
    type = {},
    wrap_any = set({ "decorated_definition" }),
    docstring = true,
  },
  javascript = js,
  typescript = ts,
  tsx = ts,
  go = {
    func = { "function_declaration", "method_declaration", "method_elem", "method_spec" },
    class = { "type_spec" },
    type = { "type_spec", "type_alias" },
    wrap = set({ "type_declaration" }),
  },
  rust = {
    func = { "function_item", "function_signature_item" },
    class = { "struct_item", "impl_item", "trait_item", "union_item", "mod_item" },
    type = { "enum_item", "type_item" },
    attrs = set({ "attribute_item" }),
  },
  java = {
    func = { "method_declaration", "constructor_declaration", "compact_constructor_declaration" },
    class = { "class_declaration", "record_declaration" },
    type = { "interface_declaration", "enum_declaration", "annotation_type_declaration" },
  },
  kotlin = {
    func = { "function_declaration", "secondary_constructor" },
    class = { "class_declaration", "object_declaration" },
    type = { "type_alias" },
  },
  c = c,
  cpp = cpp,
  php = {
    func = { "function_definition", "method_declaration" },
    class = { "class_declaration", "trait_declaration" },
    type = { "interface_declaration", "enum_declaration" },
  },
  bash = {
    func = { "function_definition" },
    class = {},
    type = {},
  },
  ruby = {
    func = { "method", "singleton_method" },
    class = { "class", "module", "singleton_class" },
    type = {},
  },
}

--- Kind of a node type in a language table (nil: not documentable).
---@param lang slop.doc.Lang
---@param t string
---@return slop.doc.Kind?
function M.kind_of(lang, t)
  for _, kind in ipairs({ "func", "class", "type" }) do
    if vim.tbl_contains(lang[kind], t) then
      return kind
    end
  end
  return nil
end

--- core.ts fallback for languages without a table.
---@param t string
---@param lang? string  parser language (Vim script's `function_declaration` is only the head of a function)
---@return slop.doc.Kind?
function M.fallback_kind(t, lang)
  local k = require("slop.core.ts").classify(t, lang)
  if k == "function" or k == "method" then
    return "func"
  elseif k == "class" then
    if t:match("interface") or t:match("enum") or t:match("type") or t:match("alias") then
      return "type"
    end
    return "class"
  end
  return nil
end

-- Comment syntax ------------------------------------------------------------------------------------

---@class slop.doc.Syntax
---@field line string[]                      line-comment leaders ("--", "//", "#")
---@field block? {[1]: string, [2]: string}  block delimiters
---@field nested? boolean                   block comments can nest
---@field docstring? boolean                 python: the answer is a docstring
---@field skip? string[]                     Lua patterns of comment lines that are never part of a doc (shebang)
---@field detached? fun(lines: string[]): boolean  a comment that documents a separate declaration
---@field directives? string[]               Lua patterns of tool directives (`// eslint-disable-next-line`): they
---                                          belong to the item below them, the doc goes above them
---@field unsafe? string[]                   trimmed lines that may change the meaning of the following code
---@field unsafe_line? string[]              extra restrictions on line comments only

--- License headers are never a doc comment (matched against every line of a comment).
M.license = { "SPDX%-License%-Identifier", "^[%p%s]*[Cc]opyright%f[%W]" }

--- Leaders of a doc comment as opposed to a plain one (`///` vs `//`, `---` vs `--`, `/**` vs `/*`).
M.doc_leaders = { "///", "//!", "/**", "/*!", "---", "##", "#'", ";;;" }

--- The doc leader a comment line starts with, nil for a plain comment (and for rulers: `////`, `-----`, `/***`).
--- A license header is several comments more often than one: the plain ones under its `Copyright` line continue
--- it, a comment in doc style under it is the item's doc.
---@param text string
---@return string?
---@return boolean? block  each block is a separate comment, even when it uses the same leader as the license
function M.doc_leader(text)
  local t = vim.trim(text)
  local long = t:match("^%-%-%[=*%[")
  if long then
    return long, true
  end
  for _, d in ipairs(M.doc_leaders) do
    if t:sub(1, #d) == d and t:sub(#d + 1, #d + 1) ~= d:sub(-1) then
      return d, d:sub(1, 2) == "/*"
    end
  end
  return nil
end

-- LuaLS/LDoc and JSDoc tags start a line after its comment leader. Examples may
-- contain literal tags, including incomplete ones.
---@param lines string[]
---@param lua boolean
---@return fun(): string?, string?
function M.tags(lines, lua)
  local i, fence = 0, nil
  return function()
    while i < #lines do
      i = i + 1
      local text = vim.trim(lines[i])
      if lua then
        text = text:gsub("^%-%-%[=*%[%s*", "")
        text = text:match("^%-%-+%s*(.*)") or text:gsub("%s*%]=*%]$", "")
      else
        text = text:gsub("^/%*+%s*", ""):gsub("^%*+%s*", ""):gsub("^//+%s*", ""):gsub("%s*%*/$", "")
      end
      if fence then
        if text:match(fence) then
          fence = nil
        end
      else
        local kind, rest = text:match("^@([%w_%-]+)(.*)$")
        if kind then
          return kind, rest
        end
        local marker = text:match("^```+") or text:match("^~~~+")
        if marker then
          fence = "^" .. marker .. marker:sub(1, 1) .. "*%s*$"
        end
      end
    end
  end
end

-- Tool directives bound to the next line or declaration. A doc inserted between them and the item would break them
-- (`eslint-disable-next-line` would apply to the doc), and the model must not rewrite them. Matched against the
-- trimmed first line of a comment.
local SLASH_DIRECTIVES = {
  "^//%s*eslint%-",
  "^/%*%s*eslint%-",
  "^//%s*@ts%-",
  "^//%s*prettier%-ignore",
  "^/%*%s*prettier%-ignore",
  "^//%s*biome%-ignore",
  "^//%s*deno%-lint%-ignore",
  "^/%*%s*istanbul ignore",
  "^/%*%s*c8 ignore",
  "^//%s*c8 ignore",
  "^//%s*NOLINT",
  "^/%*%s*NOLINT",
  "^//%s*clang%-format ",
  "^/%*%s*clang%-format ",
  "^//%s*IWYU pragma",
  "^//%s*cppcheck%-suppress",
  "^//%s*NOSONAR",
  "^//%s*noinspection",
  "^//%s*@formatter:",
  "^//%s*swiftlint:",
  "^//%s*ktlint%-",
}
local GO_DIRECTIVES = { "^//go:", "^//%s*nolint", "^//%s*lint:ignore", "^//export ", "^//line ", "^//%s*#nosec" }
local HASH_DIRECTIVES = {
  "^#%s*shellcheck ",
  "^#%s*rubocop:",
  "^#%s*:nocov:",
  "^#%s*noqa",
  "^#%s*type:",
  "^#%s*pylint:",
  "^#%s*fmt:",
  "^#%s*nolint",
  "^#%s*yamllint ",
  "^#%s*credo:",
}

local SLASH = { line = { "//" }, block = { "/*", "*/" }, directives = SLASH_DIRECTIVES }
local JSDOC = vim.tbl_extend("force", SLASH, {
  detached = function(lines)
    if lines[1]:match("^%s*/%*%*") then
      for kind in M.tags(lines, false) do
        if kind == "callback" or kind == "typedef" or kind == "file" or kind == "fileoverview" then
          return true
        end
      end
    end
    return false
  end,
})
---@cast JSDOC slop.doc.Syntax
-- Splicing happens before C/C++ comments are lexed. In a block, only a star followed by a
-- splice could form a new `*/` across lines. Include the trigraph form of a backslash.
local C_SLASH = vim.tbl_extend("force", SLASH, {
  unsafe_line = { "\\$", "%?%?/$" },
  unsafe = { "%*\\$", "%*%?%?/$" },
})
---@cast C_SLASH slop.doc.Syntax
local HASH = { line = { "#" }, skip = { "^#!" }, directives = HASH_DIRECTIVES }

---@type table<string, slop.doc.Syntax>
M.syntax = {
  lua = {
    line = { "--" },
    block = { "--[[", "]]" },
    directives = { "^%-%-%-%s*@diagnostic", "^%-%-%s*luacheck:", "^%-%-%s*stylua: ignore", "^%-%-#?%s*selene:" },
  },
  python = { line = { "#" }, docstring = true },
  javascript = JSDOC,
  javascriptreact = JSDOC,
  typescript = JSDOC,
  typescriptreact = JSDOC,
  tsx = JSDOC,
  go = {
    line = { "//" },
    block = { "/*", "*/" },
    directives = vim.list_extend(vim.deepcopy(SLASH_DIRECTIVES), GO_DIRECTIVES),
  },
  rust = vim.tbl_extend("force", SLASH, { nested = true, skip = { "^//!", "^/%*!" } }),
  -- Java translates Unicode escapes before lexing; these can form newlines and block delimiters.
  java = vim.tbl_extend("force", SLASH, { unsafe = { "\\u+000[aAdD]", "\\u+002[aAfF]" } }),
  kotlin = SLASH,
  c = C_SLASH,
  cpp = C_SLASH,
  objc = C_SLASH,
  cs = SLASH,
  swift = SLASH,
  scala = SLASH,
  dart = SLASH,
  zig = { line = { "//" } },
  php = {
    line = { "//", "#" },
    block = { "/*", "*/" },
    skip = { "^#!", "^#%[" },
    unsafe_line = { "%?>" }, -- ends PHP mode in a line comment, but is plain text in a block
    directives = vim.list_extend(vim.deepcopy(SLASH_DIRECTIVES), {
      "^//%s*phpcs:",
      "^#%s*phpcs:",
      "^//%s*@phpstan%-",
      "^/%*%*?%s*@phpstan%-",
      "^//%s*@psalm%-",
      "^/%*%*?%s*@psalm%-",
    }),
  },
  sh = HASH,
  bash = HASH,
  zsh = HASH,
  fish = HASH,
  ruby = HASH,
  perl = HASH,
  elixir = HASH,
  r = HASH,
  yaml = HASH,
  toml = HASH,
  vim = { line = { '"' } },
  haskell = { line = { "--" }, block = { "{-", "-}" } },
  sql = { line = { "--" }, block = { "/*", "*/" } },
}

--- 'commentstring' for code of filetype `ft` in `buf`: the buffer's own, or the filetype's default for code
--- embedded in another language (a <script> in a svelte file).
---@param buf integer
---@param ft string
---@return string
function M.commentstring(buf, ft)
  if ft == vim.bo[buf].filetype then
    return vim.bo[buf].commentstring
  end
  local ok, cs = pcall(vim.filetype.get_option, ft, "commentstring")
  return ok and type(cs) == "string" and cs or ""
end

--- Comment syntax of a buffer: the table above by filetype, else derived from 'commentstring'.
---@param ft string
---@param commentstring? string
---@return slop.doc.Syntax?
function M.syntax_for(ft, commentstring)
  if M.syntax[ft] then
    return M.syntax[ft]
  end
  local cs = commentstring or ""
  local pre, post = cs:match("^%s*(.-)%s*%%s%s*(.-)%s*$")
  if not pre or pre == "" then
    return nil
  end
  if post ~= "" then
    return { line = {}, block = { pre, post } }
  end
  return { line = { pre } }
end

return M
