local h = require("helpers")
local api = vim.api

-- Each key produces a single message. No history or statusline fallback: the last grid row must show
-- the failure. A subsequent key must still reach a normal-mode mapping (no hit-enter prompt).
local child = [[
  local slop = require("slop")
  vim.o.laststatus = 0
  vim.o.messagesopt = "hit-enter,history:500,progress:c"
  local function setup(opts)
    slop.setup({ ai = false, progress = opts })
  end
  setup({})
  local p = slop.progress
  local function failed(message)
    vim.api.nvim_echo({ { message } }, false, { kind = "progress", status = "failed", source = "build" })
  end
  vim.api.nvim_create_autocmd("CmdwinEnter", {
    once = true,
    callback = function()
      vim.schedule(function()
        failed("failure-in-command-window")
      end)
    end,
  })
  vim.keymap.set("n", "a", function()
    p.toggle()
    failed("failure-while-hidden")
  end)
  vim.keymap.set("n", "b", function()
    p.toggle()
    setup({ sources = { native = false } })
    failed("failure-without-native")
  end)
  vim.keymap.set("n", "c", function()
    setup({ ignore = { "build" } })
    failed("failure-filtered")
  end)
  vim.keymap.set("n", "d", function()
    setup(false)
    require("slop.core.ui.spinner").progress({
      title = "slop edit", percent = 50, message = "multiline\ntool " .. ("界"):rep(1000),
    })
  end)
  vim.keymap.set("n", "e", function()
    vim.api.nvim_set_current_line("input-reached-editor")
  end)
  vim.api.nvim_set_current_line("ready-for-progress")
]]

describe("progress in a terminal", function()
  it("preserves native failures and bounds standalone tool text without interrupting input", function()
    local buf = api.nvim_create_buf(false, true)
    api.nvim_set_current_buf(buf)
    local init = h.tmpdir("progress-tui") .. "/keys.lua"
    h.write(init, child)
    local cmd = {
      vim.v.progpath,
      "--clean",
      "-n",
      "-i",
      "NONE",
      "--cmd",
      "set rtp^=" .. vim.fn.fnameescape(h.root),
      "-c",
      "luafile " .. vim.fn.fnameescape(init),
    }
    local job = vim.fn.jobstart(cmd, { term = true, cwd = vim.fs.dirname(init), env = { TERM = "xterm-256color" } })
    assert(job > 0)
    local function expect(key, text, last_row)
      if key then
        vim.fn.chansend(job, key)
      end
      local screen
      local shown = vim.wait(5000, function()
        screen = table.concat(api.nvim_buf_get_lines(buf, last_row and -2 or 0, -1, false), "\n")
        return screen:find(text, 1, true) ~= nil
      end, 10)
      assert(shown, text .. " missing:\n" .. screen)
    end
    local ok, err = pcall(function()
      expect(nil, "ready-for-progress")
      expect("q:", "failure-in-command-window", true)
      expect(":q\ra", "failure-while-hidden", true)
      expect("b", "failure-without-native", true)
      expect("c", "failure-filtered", true)
      expect("d", "multiline tool", true)
      expect("e", "input-reached-editor")
    end)
    pcall(vim.fn.chansend, job, "\027\027:qa!\r")
    if vim.fn.jobwait({ job }, 2000)[1] == -1 then
      vim.fn.jobstop(job)
    end
    api.nvim_buf_delete(buf, { force = true })
    assert.is_true(ok, err)
  end)
end)
