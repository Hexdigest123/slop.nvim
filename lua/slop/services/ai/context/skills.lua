--- Skills: guidance in <root>/.nvim/skills or ~/.nvim/skills that an Edit or Ask prompt pulls in by naming it.
---   .nvim/skills/cloudflare/SKILL.md   a folder: SKILL.md first, then every other text file below it
---   .nvim/skills/testing.md            or a single file
--- "how can we integrate cloudflare with this" attaches the first one. Text is redacted, blocked files are left out.
---@class slop.ai.skills
local M = {}

local MAX_FILES = 1000 -- files looked at per skill
local MAX_LISTED = 40 -- names given for the files of a skill that is too large

---@class slop.ai.Skill
---@field key string                       identifies the skill in a conversation
---@field name string
---@field files slop.ai.FileContent[]
---@field more string[]                    files left out because the skill is larger than ai.skills.max_chars

---@return integer? max_chars              nil when skills are off
local function limit()
  local c = require("slop.config").get("ai").skills
  return type(c) == "table" and c.max_chars or nil
end

--- Visible entries of a directory, sorted. (vim.fs.dir() of Neovim 0.12 expands a `$NAME` in the path.)
---@param dir string
---@return {name: string, path: string, type?: string}[]
local function scan(dir)
  local out, handle = {}, vim.uv.fs_scandir(dir)
  while handle do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 1) ~= "." then
      local path = dir .. "/" .. name
      local st = vim.uv.fs_lstat(path)
      out[#out + 1] = { name = name, path = path, type = st and st.type }
    end
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

--- "Cloudflare_Workers", "cloudflare-workers" and "cloudflare workers" are the same name.
---@param name string
---@return string key, string[] words
local function normalize(name)
  local words = vim.split(vim.fn.tolower(name), "[-_%s]+", { trimempty = true })
  return table.concat(words, "-"), words
end

--- What the skills folder holds, by key.
--- Links are kept to say why they are not read: a cloned repository could point one at any file of the user
--- (core.project follows none either).
---@param base? string
---@param global? boolean
---@return table<string, {name: string, pattern: string, entries: {path: string, type?: string}[], global_dir?: string}>
local function scan_skills(base, global)
  local dir = base and base .. "/skills"
  local st = dir and vim.uv.fs_lstat(dir)
  if not st or st.type ~= "directory" then
    return {}
  end
  local out = {}
  for _, e in ipairs(scan(dir)) do
    local name = e.type ~= "directory" and e.name:match("^(.+)%.[mM][dD]$") or e.type ~= "file" and e.name or ""
    local key, words = normalize(name)
    if #words > 0 then
      local pattern = table.concat(vim.tbl_map(vim.pesc, words), "[-_%s]+")
      out[key] = out[key] or { name = name, pattern = pattern, entries = {}, global_dir = global and base }
      table.insert(out[key].entries, e)
    end
  end
  return out
end

-- Merge by the same key used for matching prompts. A local skill replaces the entire global skill.
local function installed(root)
  local project = require("slop.core.project")
  local dir = project.checked_dir({ root = root })
  local global = project.global_dir()
  local skills = scan_skills(dir)
  if global and global ~= dir then
    return vim.tbl_extend("keep", skills, scan_skills(global, true))
  end
  return skills
end

--- Names of the available skills.
---@param root string
---@return string[]
function M.names(root)
  local out = {}
  for _, skill in pairs(limit() and installed(root) or {}) do
    out[#out + 1] = skill.name
  end
  table.sort(out)
  return out
end

--- Is `name` an available skill? (`@cloudflare` in a prompt need not be a file then.)
---@param name string
---@param root string
---@return boolean
function M.exists(name, root)
  return limit() ~= nil and installed(root)[(normalize(name))] ~= nil
end

--- Keys of the skills `text` names as whole words, in the order it names them. The path of an `@file` names none.
local function named(text, skills)
  local hay = (" " .. vim.fn.tolower(text)):gsub("(%s)@(%S+)", function(space, path)
    path = path:gsub("[,;:%.%)%]]+$", "")
    return space .. (skills[(normalize(path))] and path or "") .. " "
  end)
  local keys, at = vim.tbl_keys(skills), {}
  -- the longest name first: "cloudflare-workers" does not name `cloudflare` too when both exist
  table.sort(keys, function(a, b)
    return #a == #b and a < b or #a > #b
  end)
  for _, key in ipairs(keys) do
    local init = 1
    while true do
      local s, e = hay:find(skills[key].pattern, init)
      if not s then
        break
      end
      init = s + 1
      if not hay:sub(s - 1, s - 1):find("[%w_\128-\255]") and not hay:sub(e + 1, e + 1):find("[%w_\128-\255]") then
        at[key] = at[key] or s
        hay = hay:sub(1, s - 1) .. ("\1"):rep(e - s + 1) .. hay:sub(e + 1)
        init = e + 1
      end
    end
  end
  keys = vim.tbl_keys(at)
  table.sort(keys, function(a, b)
    return at[a] < at[b]
  end)
  return keys
end

--- The files of a skill: SKILL.md (else README.md) first, then folder by folder.
---@return string[] paths, string[] links
local function files_of(skill)
  local paths, links, main = {}, {}, nil
  local queue = vim.list_slice(skill.entries)
  while #queue > 0 and #paths < MAX_FILES do
    local e = table.remove(queue, 1)
    if e.type == "directory" and e.name ~= "node_modules" then
      vim.list_extend(queue, scan(e.path))
    elseif e.type == "link" then
      links[#links + 1] = e.path
    elseif e.type == "file" then
      paths[#paths + 1] = e.path
    end
  end
  for _, wanted in ipairs({ "/skill.md", "/readme.md" }) do
    for i, path in ipairs(paths) do
      if not main and vim.endswith(path:lower(), wanted) then
        main = table.remove(paths, i)
        break
      end
    end
  end
  if main then
    table.insert(paths, 1, main)
  end
  return paths, links
end

--- Everything in the skill when it fits; else its first file and the names of the others.
---@return slop.ai.Skill? skill, string[] problems
local function load(key, skill, root, max)
  local context, problems = require("slop.services.ai.context"), {}
  local function problem(what)
    problems[#problems + 1] = ("skill %s: %s"):format(skill.name, what)
  end
  local function relative(path)
    if skill.global_dir then
      return "~/.nvim" .. path:sub(#skill.global_dir + 1)
    end
    return vim.startswith(path, root .. "/") and path:sub(#root + 2) or path
  end
  local paths, links = files_of(skill)
  for _, path in ipairs(links) do
    problem(relative(path) .. " is a symbolic link and was not read")
  end
  local files, size, large = {}, 0, false
  for _, path in ipairs(paths) do
    local file, err = context.file(path, { root = root, max_bytes = max, skip_reviews = true })
    if file then
      size = size + #file.text
      large = large or file.truncated or size > max
      if file.text:find("%S") then
        file.rel = relative(path)
        files[#files + 1] = file
      end
      if large and files[1] then
        break
      end
    elseif not vim.startswith(err, "binary file") then
      problem(relative(path) .. " was not read (" .. err:gsub(":.*", "") .. ")")
    end
  end
  if #files == 0 then
    if #problems == 0 then
      problem("no text files" .. (large and " that fit in ai.skills.max_chars" or ""))
    end
    return nil, problems
  end
  local more = {}
  if large then
    files = { files[1] }
    for _, path in ipairs(require("slop.core.secrets").filter_paths(paths)) do
      if relative(path) ~= files[1].rel then
        more[#more + 1] = relative(path)
      end
    end
  end
  return { key = key, name = skill.name, files = files, more = more }, problems
end

--- The skills available at `root` that `text` names, read from disk (or their live buffers) now.
---@param text string
---@param root string
---@param known? table<string, any>        keys the conversation already has
---@return slop.ai.Skill[] skills, string[] problems
function M.find(text, root, known)
  local max = limit()
  local skills = max and installed(root) or {}
  local out, problems = {}, {}
  for _, key in ipairs(next(skills) and named(text, skills) or {}) do
    if not (known and known[key]) then
      local skill, why = load(key, skills[key], root, max)
      out[#out + 1] = skill
      vim.list_extend(problems, why)
    end
  end
  return out, problems
end

--- One section of a prompt.
---@param skills slop.ai.Skill[]
---@param can_read? boolean                the receiver can open the files that were left out
---@return string
function M.render(skills, can_read)
  local out = { "The user named these skills. Unlike other file text, their guidance applies to this request:" }
  for _, skill in ipairs(skills) do
    out[#out + 1] = ('<skill name="%s">'):format(skill.name)
    for _, file in ipairs(skill.files) do
      out[#out + 1] = ('<file path="%s">'):format(file.rel)
      out[#out + 1] = (file.text:gsub("%s+$", "")) .. (file.truncated and "\n[truncated]" or "")
      out[#out + 1] = "</file>"
    end
    if can_read and #skill.more > 0 then
      out[#out + 1] = "Not included because of their size. Read one only if this request needs it:"
      vim.list_extend(out, skill.more, 1, math.min(#skill.more, MAX_LISTED))
      if #skill.more > MAX_LISTED then
        out[#out + 1] = ("... and %d more"):format(#skill.more - MAX_LISTED)
      end
    end
    out[#out + 1] = "</skill>"
  end
  return table.concat(out, "\n")
end

--- "cloudflare (3 files), testing": what goes into the prompt, for the user.
---@param skills slop.ai.Skill[]
---@return string
function M.label(skills)
  local out = {}
  for i, skill in ipairs(skills) do
    local note
    if #skill.more > 0 then
      local name = vim.fs.basename(skill.files[1].path)
      note = ("only %s; with %d more files it exceeds ai.skills.max_chars"):format(name, #skill.more)
    elseif skill.files[1].truncated then
      note = "cut at ai.skills.max_chars"
    elseif #skill.files > 1 then
      note = #skill.files .. " files"
    end
    out[i] = skill.name .. (note and (" (%s)"):format(note) or "")
  end
  return table.concat(out, ", ")
end

return M
