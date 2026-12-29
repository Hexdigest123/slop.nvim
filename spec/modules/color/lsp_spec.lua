local h = require("helpers")
local api = vim.api

-- A real Neovim client with an in-process server. The server alone knows what the token means.
describe("color with textDocument/documentColor", function()
  local client, requests, normal

  before_each(function()
    h.reset()
    h.source_plugin()
    require("slop").setup({ ai = false, cloak = false, context = false, todo = false })
    vim.cmd("redraw!")
    api.nvim__inspect_cell(1, 0, 0)
    normal = api.nvim_get_hl(0, { name = "Normal" })
    api.nvim_set_hl(0, "Normal", { bg = 0 })
    local path = h.tmpdir("theme")
    h.write(path .. "/colors.css", "/* é */ .red { color: red; background: parcel; border-color: #F00; }\n")
    vim.cmd.edit(path .. "/colors.css")
    vim.cmd("set nolist nonumber signcolumn=no")
    requests = {}
    local id = vim.lsp.start({
      name = "test-color",
      root_dir = path,
      cmd = function(dispatchers)
        local seq = 0
        return {
          request = function(method, _, respond)
            seq = seq + 1
            if method == "initialize" then
              respond(
                nil,
                { capabilities = { colorProvider = true, positionEncoding = "utf-16", textDocumentSync = 1 } }
              )
            elseif method == "textDocument/documentColor" then
              requests[#requests + 1] = respond
            elseif method == "shutdown" then
              respond(nil, nil)
            end
            return true, seq
          end,
          notify = function(method)
            if method == "exit" then
              dispatchers.on_exit(0, 0)
            end
            return true
          end,
          is_closing = function()
            return false
          end,
          terminate = function() end,
        }
      end,
    })
    client = assert(vim.lsp.get_client_by_id(id))
    assert.truthy(vim.wait(1000, function()
      return #requests > 0
    end))
  end)

  after_each(function()
    if client then
      client:stop()
      vim.wait(1000, function()
        return not vim.lsp.get_client_by_id(client.id)
      end)
    end
    vim.lsp.document_color.enable(true, nil, { style = "background" })
    require("slop").setup({ color = false })
    vim.cmd("silent! %bwipe!")
    api.nvim_set_hl(0, "Normal", normal)
  end)

  local function value(col, len, r, g, b, a)
    return {
      range = { start = { line = 0, character = col }, ["end"] = { line = 0, character = col + len } },
      color = { red = r, green = g, blue = b, alpha = a },
    }
  end

  local function cell(col)
    return api.nvim__inspect_cell(1, 0, col)[2]
  end

  it("uses only the server's ranges, blends the original alpha and keeps local previews while waiting", function()
    vim.cmd("redraw!")
    assert.is_nil(cell(22).background)
    assert.equal(0xff0000, cell(61).background)
    requests[1](nil, {
      value(22, 3, 1, 0, 0, 1),
      value(39, 6, 1, 1, 1, 0.2),
      value(61, 4, 0, 0, 1, 1), -- precedence over the local parser
    })
    vim.cmd("redraw!")
    assert.is_nil(cell(9).background, "selector")
    assert.equal(0xff0000, cell(22).background)
    assert.equal(0, cell(22).foreground)
    assert.equal(0x333333, cell(39).background)
    assert.equal(0xffffff, cell(44).foreground)
    assert.is_nil(cell(45).background)
    assert.equal(0x0000ff, cell(61).background)
    assert.equal(1, #requests, "Neovim's request is sufficient")
    api.nvim_set_current_line("#FFFFFF")
    vim.cmd("redraw!")
    assert.equal(0xffffff, cell(0).background)
    assert.truthy(vim.wait(1000, function()
      return #requests >= 2
    end))
    requests[2](nil, {})
    vim.cmd("redraw!")
    assert.equal(0, cell(0).foreground)
    assert.equal(2, #requests)
    require("slop").color.disable()
    assert.is_true(vim.lsp.document_color.is_enabled({ bufnr = 0 }))
  end)

  it("tracks unchanged tokens during edits, releases changed tokens and clears anchors on disable", function()
    requests[1](nil, { value(39, 6, 1, 1, 1, 0.2), value(61, 4, 0, 0, 1, 1) })
    vim.cmd("redraw!")
    assert.equal(0x333333, cell(39).background)
    local ns = api.nvim_get_namespaces()["slop.color.lsp." .. client.id]
    assert.equal(2, #api.nvim_buf_get_extmarks(0, ns, 0, -1, {}))
    api.nvim_buf_set_text(0, 0, 0, 0, 0, { "  " })
    vim.cmd("redraw")
    assert.equal(0x333333, cell(41).background)
    assert.equal(0xffffff, cell(41).foreground)
    assert.equal(0x0000ff, cell(63).background)
    -- Replace F in #F00 (the earlier é occupies two bytes). Its old server color must yield immediately.
    api.nvim_buf_set_text(0, 0, 65, 0, 66, { "0" })
    vim.cmd("redraw")
    assert.equal(0, cell(63).background)
    assert.equal(0x333333, cell(41).background)
    require("slop").color.disable()
    assert.same({}, api.nvim_buf_get_extmarks(0, ns, 0, -1, {}))
  end)

  it("gives a larger server range precedence over an embedded numeric literal", function()
    local token = "bg-[#ff0000]/50"
    api.nvim_set_current_line(token .. " #F00")
    assert.truthy(vim.wait(1000, function()
      return #requests >= 2
    end))
    requests[#requests](nil, { value(0, #token, 1, 0, 0, 0.5) })
    vim.cmd("redraw!")
    for col = 0, #token - 1 do
      assert.equal(0x800000, cell(col).background)
      assert.equal(0xffffff, cell(col).foreground)
    end
    assert.equal(0xff0000, cell(#token + 1).background)
  end)

  it("releases extended literals and detached server colors on a normal redraw", function()
    vim.lsp.document_color.enable(true, nil, { style = function() end })
    requests[#requests](nil, { value(39, 6, 1, 1, 1, 0.2), value(61, 4, 0, 0, 1, 1) })
    vim.cmd("redraw!")
    assert.equal(0x0000ff, cell(61).background)
    api.nvim_buf_set_text(0, 0, 66, 0, 66, { "FF0" }) -- extend #F00 to #F00FF0 after the two-byte é
    vim.cmd("redraw")
    for col = 61, 67 do
      assert.equal(0xf00ff0, cell(col).background)
    end
    assert.equal(0x333333, cell(39).background)
    vim.lsp.document_color.enable(false, { bufnr = 0 })
    vim.cmd("redraw")
    assert.is_nil(cell(39).background)
  end)

  it("distinguishes Unicode letters from whitespace at the edges of anchored colors", function()
    vim.lsp.document_color.enable(true, nil, { style = function() end })
    requests[#requests](nil, { value(22, 3, 1, 0, 0, 1), value(39, 6, 0, 1, 0, 1), value(61, 4, 0, 0, 1, 1) })
    vim.cmd("redraw!")
    assert.equal(0xff0000, cell(22).background)
    assert.equal(0x00ff00, cell(39).background)
    assert.equal(0x0000ff, cell(61).background)
    local line = api.nvim_get_current_line()
    local _, hex_end = line:find("#F00", 1, true)
    local _, last = line:find("parcel", 1, true)
    assert(hex_end and last, "fixture should contain both anchored colors")
    local first = line:find("red;", 1, true) - 1
    api.nvim_buf_set_text(0, 0, hex_end, 0, hex_end, { vim.fn.nr2char(0x3000) }) -- ideographic space
    api.nvim_buf_set_text(0, 0, last, 0, last, { "色" })
    api.nvim_buf_set_text(0, 0, first, 0, first, { "é" })
    vim.cmd("redraw")
    assert.is_nil(cell(23).background)
    assert.is_nil(cell(40).background)
    assert.equal(0x0000ff, cell(64).background)
  end)

  it("drops cached colors while a new custom style waits for a reply", function()
    vim.lsp.document_color.enable(true, nil, { style = function() end })
    requests[#requests](nil, { value(39, 6, 1, 1, 1, 0.2) })
    vim.cmd("redraw!")
    assert.equal(0x333333, cell(39).background)
    vim.lsp.document_color.enable(true, nil, { style = function() end })
    vim.cmd("redraw")
    assert.is_nil(cell(39).background)
    requests[#requests](nil, { value(39, 6, 1, 0, 0, 1) })
    vim.cmd("redraw")
    assert.equal(0xff0000, cell(39).background)
  end)

  it("updates on a normal redraw with a custom LSP style that sets no marks", function()
    vim.lsp.document_color.enable(true, nil, { style = function() end })
    vim.cmd("redraw!")
    assert.is_nil(cell(39).background)
    requests[#requests](nil, { value(39, 6, 1, 1, 1, 0.2) })
    vim.cmd("redraw")
    assert.equal(0x333333, cell(39).background)
    local count = #requests
    api.nvim_buf_set_text(0, 0, 0, 0, 0, { " " })
    vim.cmd("redraw")
    assert.equal(0x333333, cell(40).background)
    assert.truthy(vim.wait(1000, function()
      return #requests > count
    end))
    requests[#requests](nil, {})
    vim.cmd("redraw")
    assert.is_nil(cell(40).background)
  end)
end)
