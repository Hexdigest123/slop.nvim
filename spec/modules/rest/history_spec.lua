local h = require("helpers")
local parser = require("slop.modules.rest.parser")

local function requests(text)
  return parser.parse(vim.split(text, "\n", { plain = true }), "/p/a.http").requests
end

describe("rest history: finding a request again", function()
  local history
  before_each(function()
    h.reset()
    vim.notify = function() end
    require("slop").setup({})
    history = require("slop.modules.rest.history")
  end)

  local FILE = "###\nDELETE http://x/items/1\n\n###\nGET http://x/items\nAccept: a\n\n###\nPOST http://x/items\n\n{}"

  --- Fingerprint of request `i` of FILE, then the request located in `text`.
  local function relocate(i, text)
    local before = requests(FILE)
    local found = history.locate(requests(text), history.fingerprint(before[i], before))
    return found and (found.method .. " " .. found.url) or nil
  end

  it("lines added or removed above it: the same request, never the one on its old line", function()
    -- the DELETE now sits on line 5, where the GET was
    assert.equal("GET http://x/items", relocate(2, "# a\n# b\n\n" .. FILE))
    local without_delete = "###\nGET http://x/items\nAccept: a\n\n###\nPOST http://x/items\n\n{}"
    assert.equal("GET http://x/items", relocate(2, without_delete))
    local post_first = "###\nPOST http://x/items\n\n{}\n" .. FILE:gsub("\n###\nPOST.*$", "")
    assert.equal("POST http://x/items", relocate(3, post_first))
  end)

  it("its headers or body edited: the only request with that method and URL", function()
    local edited = FILE:gsub("Accept: a", "Accept: b\nX-New: 1")
    assert.equal("GET http://x/items", relocate(2, "# moved\n" .. edited))
  end)

  it("its URL edited in place: the request at its position, when every other request is unchanged", function()
    local edited = FILE:gsub("GET http://x/items", "GET http://x/items?page=2")
    assert.equal("GET http://x/items?page=2", relocate(2, "# moved too\n" .. edited))
  end)

  it("position alone cannot change the method or replace a named request with another name and URL", function()
    assert.is_nil(relocate(2, (FILE:gsub("GET http://x/items", "DELETE http://x/items/2"))))
    assert.is_nil(relocate(3, (FILE:gsub("POST http://x/items", "POST http://x/orders"))))
    local before = requests("### List\nGET http://x/items")
    local fp = history.fingerprint(before[1], before)
    assert.is_nil(history.locate(requests("### Other\nGET http://x/other"), fp))
    fp.method = nil -- older history cannot establish a method match for a position-only fallback
    fp.route = nil
    assert.is_nil(history.locate(requests("### List\nDELETE http://x/items"), fp))
    assert.is_nil(history.locate(requests("###\nDELETE http://x/items/2"), fp))
  end)

  it("edited and no longer where it was among the others: nil (rather no request than another one)", function()
    local edited = FILE:gsub("GET http://x/items", "GET http://x/v2/items")
    assert.is_nil(relocate(2, edited .. "\n###\nGET http://x/more")) -- a request was added
    assert.is_nil(relocate(2, (edited:gsub("###\nDELETE http://x/items/1\n\n", "")))) -- one was removed
    assert.is_nil(relocate(2, "###\nDELETE http://x/items/1\n\n###\nPOST http://x/items\n\n{}")) -- it is gone
  end)

  it("identical requests: the one closest to the old line (they send the same)", function()
    local twice = "###\nGET http://x/a\n###\nGET http://x/b\n###\nGET http://x/a"
    local before = requests(twice)
    local found = history.locate(requests("# c\n" .. twice), history.fingerprint(before[3], before))
    assert.equal(7, found.line)
  end)

  it("two requests with the same method and URL but other bodies are not mixed up", function()
    local two = '###\nPOST http://x/o\n\n{"a": 1}\n###\nPOST http://x/o\n\n{"a": 2}'
    local before = requests(two)
    -- the second one's body is edited and a comment is added above: by position, the others being unchanged
    local fp = history.fingerprint(before[2], before)
    local found = history.locate(requests("# c\n" .. two:gsub('"a": 2', '"a": 3')), fp)
    assert.equal('{"a": 3}', found.body)
    -- ... and the other one is not what it was either: no telling which is meant
    local both = '###\nPOST http://x/o\n\n{"a": 3}\n###\nPOST http://x/o\n\n{"a": 4}'
    assert.is_nil(history.locate(requests(both), fp))
  end)

  it("named requests are found by name; a name that is there twice by what the request is", function()
    local named = "### A\n# @name a\nGET http://x/a\n### B\n# @name b\nGET http://x/b"
    local before = requests(named)
    local fp = history.fingerprint(before[2], before)
    local swapped = "### B\n# @name b\nGET http://x/b-edited\n### A\n# @name a\nGET http://x/a"
    assert.equal("http://x/b-edited", history.locate(requests(swapped), fp).url)
    assert.equal("http://x/b-edited", history.locate(requests("### B\n# @name b\nGET http://x/b-edited"), fp).url)
    local dup = "# @name b\nGET http://x/other\n###\n# @name b\nGET http://x/b"
    assert.equal("http://x/b", history.locate(requests(dup), fp).url)
    -- renamed, text unchanged
    assert.equal("renamed", history.locate(requests("# @name renamed\nGET http://x/b"), fp).name)
  end)

  it("an entry without a fingerprint (an older history file) is only found by name", function()
    local reqs = requests("###\nDELETE http://x/1\n###\n# @name keep\nGET http://x/2")
    assert.is_nil(history.locate(reqs, { line = 2 }))
    assert.equal("GET", history.locate(reqs, { name = "keep", line = 9 }).method)
  end)
end)

describe("rest history file", function()
  local history, root
  before_each(function()
    h.reset()
    vim.notify = function() end
    require("slop").setup({})
    history = require("slop.modules.rest.history")
    root = h.tmpdir("histroot")
    vim.fn.mkdir(root .. "/.git", "p")
  end)

  local function on_disk()
    return vim.json.decode(h.read(root .. "/.nvim/state/rest/history.json"))
  end

  it("is read again when another Neovim instance wrote it: neither side loses what it stored", function()
    local req = requests("# @name one\nGET http://x/1")[1]
    req.file = root .. "/a.http"
    history.touch(root, req) -- this instance has the file in memory now
    assert.is_nil(history.env(root))
    -- another instance selects an env
    local other = on_disk()
    other.env = "dev"
    vim.wait(20)
    h.write(root .. "/.nvim/state/rest/history.json", vim.json.encode(other))
    assert.equal("dev", history.env(root))
    local req2 = requests("# @name two\nGET http://x/2")[1]
    req2.file = root .. "/a.http"
    history.touch(root, req2)
    assert.equal("dev", on_disk().env)
    assert.are.same({ "a.http#two", "a.http#one" }, on_disk().recent)
    -- and the other way round: this instance's selection survives the other one's write of `recent`
    history.set_env(root, "prod")
    assert.equal("prod", on_disk().env)
  end)

  it("stores hashes, not the request: no URL (API keys in query strings) in the history file", function()
    local req = requests("###\nGET http://x/items?api_key=SECRET-IN-URL\nAuthorization: Bearer TOKEN")[1]
    req.file = root .. "/a.http"
    history.touch(root, req, history.fingerprint(req, { req }))
    local text = h.read(root .. "/.nvim/state/rest/history.json")
    assert.falsy(text:find("SECRET", 1, true), text)
    assert.falsy(text:find("TOKEN", 1, true), text)
    local last = history.last(root)
    assert.equal("a.http", last.file)
    assert.equal(2, last.line)
    assert.equal(64, #last.sig)
    assert.equal(1, last.index)
  end)

  it("a hand-edited or damaged history file never makes last() return garbage", function()
    for _, text in ipairs({
      "{",
      "[1, 2, 3]",
      '{"recent": "x", "last": {"file": 5}}',
      '{"last": {"file": "a.http", "line": "abc"}}',
      '{"last": {"file": "a.http", "line": 3, "name": 7}}',
      '{"last": "a.http"}',
      "null",
    }) do
      history.reset()
      h.write(root .. "/.nvim/state/rest/history.json", text)
      assert.is_nil((history.last(root)), text)
      assert.are.same({}, history.ranks(root), text)
    end
  end)

  it("rejects links above nested state reads, including cookie open and clear", function()
    require("slop").setup({ project = { dir = "tools/nvim" } })
    local outside = h.tmpdir("external") .. "/nvim/state/rest"
    h.write(outside .. "/history.json", '{"env":"outside"}')
    h.write(outside .. "/cookies-none.txt", "outside")
    assert(vim.uv.fs_symlink(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(outside))), root .. "/tools"))
    assert.is_nil(history.env(root))
    assert.is_nil(history.cookie_file(root, false))
    assert.is_nil(history.cookie_jar(root, false))
    local cwd = vim.fn.getcwd()
    vim.cmd.cd(root)
    local api = require("slop.modules.rest.api")
    local buf = vim.api.nvim_get_current_buf()
    api.open_cookies()
    api.clear_cookies()
    vim.cmd.cd(cwd)
    assert.equal(buf, vim.api.nvim_get_current_buf())
    assert.equal("outside", h.read(outside .. "/cookies-none.txt"))
  end)

  it("a request run from an unnamed buffer is the last one: last() then has no file request to offer", function()
    local req = requests("# @name one\nGET http://x/1")[1]
    req.file = root .. "/a.http"
    history.touch(root, req)
    assert.equal("a.http", history.last(root).file)
    local unnamed = requests("GET http://x/2")[1]
    unnamed.file = nil
    history.touch(root, unnamed)
    local last, buffer = history.last(root)
    assert.is_nil(last)
    assert.is_true(buffer)
    assert.equal("[buffer]#L1", on_disk().recent[1])
  end)
end)
