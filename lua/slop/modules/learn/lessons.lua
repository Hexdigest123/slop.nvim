--- Use the same parsers as regular files, without enabling a service in a scratch buffer.
local function color(line, mark)
  require("slop.modules.color.parse").scan(line, 0, function(col, stop, rgb)
    vim.api.nvim_set_hl(0, "SlopLearnColor", { bg = rgb, fg = require("slop.modules.color.convert").foreground(rgb) })
    mark(col, stop, "SlopLearnColor")
  end)
end

local function todo(line, mark)
  local keywords = require("slop.modules.todo.keywords")
  local words = keywords.compile({ keywords = keywords.defaults }).by_word
  for _, hit in ipairs(keywords.match(line, words)) do
    mark(hit.col, hit.kw_end, "Todo")
  end
end

local function request(line, mark)
  local method = require("slop.modules.rest.parser").request_line(line)
  if method and vim.startswith(line, method) then
    mark(0, #method, "Keyword")
  end
end

--- The samples use one small project. Keep each instruction short.
return function(t)
  t.section("First steps")
  t.edit(
    "start",
    "Fix a word",
    "This is a practice tab. Your files stay as they are.",
    "Press x to remove the extra p.",
    "Slop|p is ready.",
    "Slop is ready.",
    "Press Esc. Put the cursor on the last p. Press x."
  )
  t.find(
    "move",
    "Move down",
    "Use j to go down. Use k to go up.",
    "Move to the line with the star.",
    "tea\nmilk\n* honey\nwater",
    3,
    "Press j twice. Then press Enter."
  )
  t.edit(
    "write",
    "Add some text",
    "Press i to type. Press Esc to stop.",
    "Add hot before tea. Include a space.",
    "Make |tea.",
    "Make hot tea.",
    "Press i. Type hot and a space. Press Esc."
  )
  t.keys("learn", "Try a command", "Type the colon too. You will see a sample result.", {
    { ":Slop modules", "List the Slop tools.", "marks   available\nlearn   loaded\nhello   disabled" },
    { ":help slop", "Open the Slop manual.", "Slop help  /  Commands, keys and examples" },
    { ":Tutor", "Open Neovim's own lessons on the basics.", "Neovim Tutorial  /  Chapter 1" },
  })
  t.keys("help", "Check your setup", "Outside this lesson, Tab can finish a command.", {
    { ":Slop health", "Check for missing tools.", "Git: OK    curl: OK" },
    { ":Slop log", "Read recent messages.", "No errors." },
    { ":Slop modules", "List all modules again.", "learn   loaded", true },
  })
  t.keys("hello", "Try a small module", "Hello is off by default. A switch lasts until you quit.", {
    { ":Slop modules enable hello", "Turn on Hello.", "hello   loaded" },
    { ":Slop hello Ada", "Say hello to Ada.", "Hello, Ada!" },
    { ":Slop modules disable hello", "Turn it off again.", "hello   disabled" },
  })
  t.edit(
    "options",
    "Keep a setting",
    "Put Slop options in setup(). With lazy.nvim, use opts.",
    "Set enabled to true for Hello.",
    "hello = { enabled = |false }",
    "hello = { enabled = true }",
    "Press ciw to change the word. Type true. Press Esc."
  )
  t.edit(
    "remap",
    "Pick your own key",
    "Set a key under keymaps. Use false to turn it off.",
    "Change the terminal key from tt to ts.",
    'term = { keymaps = { toggle = "<leader>t|t" } }',
    'term = { keymaps = { toggle = "<leader>ts" } }',
    "Press rs. This replaces the last t with s."
  )

  t.section("Slop · Files and notes")
  t.keys("marks", "Keep a file close", "A mark saves a file and your place in it.", {
    { "@marks.add", "Mark the open file.", "1   tea.lua" },
    { "@marks.menu", "Open the list. You can edit its lines.", "1   tea.lua\n2   tea_test.lua" },
    { "@marks.menu", "Close the list to save it.", "Back in tea_test.lua." },
    { "@marks.select_1", "Jump to the first mark.", "tea.lua:8   return cups" },
  })
  t.edit(
    "sort-marks",
    "Put the test first",
    "The marks menu works like a text file.",
    "Swap the two lines. Try dd then p.",
    "tea.lua\ntea_test.lua",
    "tea_test.lua\ntea.lua",
    "On the first line, press dd. Then press p."
  )
  t.keys("mark-sets", "Keep two lists", "Each project has its own lists.", {
    { ":Slop marks set tests", "Start a list called tests.", "tests   (empty)" },
    { "@marks.add", "Mark tea_test.lua.", "tests   1   tea_test.lua", true },
    { ":Slop marks set default", "Return to the first list.", "default   1   tea.lua" },
  })
  t.keys("mark-views", "Open a mark beside your file", "Use a split to see both files at once.", {
    { "@marks.menu", "Open the marks menu.", "> tea.lua\n  cup.lua", true },
    { "j", "Move to cup.lua.", "  tea.lua\n> cup.lua" },
    { "@marks.menu_vsplit", "Open it on the side.", "tea.lua    │ cup.lua" },
    { ":Slop marks next", "Jump to the next mark.", "tea.lua" },
    { ":Slop marks remove cup.lua", "Drop cup.lua from the list.", "1   tea.lua" },
  })
  t.edit(
    "todo",
    "Leave a note",
    "Slop finds TODO: in comments. FIX: marks a bug.",
    "Add the missing colon after TODO.",
    "-- TODO| boil water",
    "-- TODO: boil water",
    "Press i. Type a colon. Press Esc.",
    todo
  )
  t.keys("find-todos", "Find work for Ada", "Write TODO(ada): to put a name on a task.", {
    {
      "@todo.list",
      "See the tasks in this project.",
      "tea.lua   TODO(ada): boil water\ncup.lua   FIX(lee): add a handle",
    },
    { ":Slop todo list author=ada changed", "Find Ada's tasks in changed files.", "tea.lua   TODO(ada): boil water" },
    { ":Slop todo qf FIX", "Put bugs in the quickfix list.", "cup.lua:4   FIX(lee): add a handle" },
    { ":Slop todo next", "Jump to the next note in this file.", "cup.lua:12   NOTE: wash by hand" },
  })
  t.keys("context", "Find the start of a block", "Slop pins the name of a long function at the top.", {
    { ":Slop context pick", "See the blocks around your cursor.", "2     if ready then\n1   function brew()" },
    { "<Esc>", "Close the list.", "6       pour()" },
    { ":Slop context goto 2", "Jump up two levels.", "1   function brew()" },
    { ":Slop context toggle", "Hide the pinned lines.", "The code stays in place. This needs a Tree-sitter parser." },
  })
  t.edit(
    "color",
    "Change a color",
    "Slop shows colors as you type. Watch the red turn green.",
    "Change #f00 to #0f0.",
    "color: #|f00;",
    "color: #0f0;",
    "Press r0 to replace f. Press l then rf.",
    color
  )
  t.keys("swatches", "Read a color code", "Slop also knows rgb(), hsl() and other color formats.", {
    { ":Slop color toggle", "Hide the colors.", "color: rgb(0, 255, 0);" },
    { ":Slop color enable", "Show the colors again.", "rgb(0, 255, 0) is green." },
  })
  t.keys("cloak", "Hide a value", "Cloak hides values in .env files. Copy still gets the text.", {
    { "@cloak.preview_line", "Peek at the current line.", "TEA=green    Move away to hide it again." },
    { ":Slop cloak status", "Check the mask for this file.", "TEA=*****    Masks are on." },
    { "@cloak.toggle", "Switch masks off in all files.", "TEA=green    Slop still hides secrets from AI." },
    { "@cloak.toggle", "Hide the values again.", "TEA=*****", true },
  })

  t.section("Slop · Tools")
  t.keys("term", "Open a terminal", "A hidden shell keeps running.", {
    { "@term.toggle", "Open the project shell.", "Terminal   $ _" },
    { "@term.normal_mode", "Leave Terminal mode.", "Normal mode   You can scroll now." },
    { "@term.toggle", "Hide the shell.", "Back in tea.lua.", true },
    {
      "@term.split",
      "Show the same shell below the file.",
      "tea.lua\n─────────────\nTerminal   $ _",
    },
    { "@term.vsplit", "Move it to the right.", "tea.lua    │ Terminal   $ _" },
  })
  t.keys("shells", "Keep two shells", "Use names to keep a server apart from tests.", {
    { ":Slop term use server", "Start the server shell.", "server   $ _" },
    { "@term.normal_mode", "Leave Terminal mode. Keep the shell open.", "server   Normal mode", true },
    { ":Slop term use tests", "Switch to the test shell.", "tests    $ _" },
    { "@term.normal_mode", "Leave Terminal mode again.", "tests    Normal mode", true },
    { ":Slop term use", "List the running shells.", "  server\n* tests" },
    { "<Esc>", "Stay in the test shell.", "tests    Normal mode" },
    { ":Slop term kill", "Stop the test shell.", "server is still running." },
  })
  t.keys("send", "Send a line to the shell", "Read the line first. Sending it can run it.", {
    { "V", "Select the whole line.", "> echo tea" },
    { "@term.send", "Send the selection.", "$ echo tea\ntea" },
    { ":Slop term exec pwd", "Run a command from a file.", "$ pwd\n/home/ada/tea" },
  })
  t.keys("command", "Save a shell command", "Put one command per line in .nvim/commands.txt.", {
    { ":Slop command edit", "Open the project list.", "git status\n@Show :: echo {{name}}" },
    { "@command.pick", "Open the picker after saving.", "> git status\n  Show" },
    { "<CR>", "Choose git status. Read it before you run it.", ":!git status" },
    { "<Esc>", "Cancel. A second Enter would run it.", "Nothing ran." },
  })
  t.edit(
    "arguments",
    "Ask for a value",
    "Use {{name}} for a prompt. Slop quotes the answer.",
    "Add a second } to finish the prompt.",
    "@Show :: echo {{name|}",
    "@Show :: echo {{name}}",
    "Press A. Type one }. Press Esc."
  )
  t.keys("progress", "Stop a task", "The corner shows running tasks. A tick means done.", {
    { ":Slop progress history", "See which tasks have finished.", "✓   Check tools    2 seconds" },
    { "<Esc>", "Close the list.", "Ask   30%" },
    { ":Slop progress cancel", "Find the number of a running task.", "7   Ask    30%" },
    { "<Esc>", "Close the picker. You can also use the number.", "Ask   35%" },
    { ":Slop progress cancel 7", "Stop task 7.", "7   Ask   cancelled" },
    { ":Slop progress toggle", "Hide the corner view.", "Other tasks keep running." },
  })
  t.find(
    "project",
    "Share a command",
    "Slop reads the project list first. It also reads ~/.nvim/.",
    "Pick the file for commands in every project.",
    "tea/.nvim/commands.txt\n~/.nvim/commands.txt\ntea/commands.txt",
    2,
    "Look for the path that starts with ~. Press j."
  )

  t.section("Slop · Web requests")
  t.edit(
    "rest",
    "Build a request",
    "Use .http or .rest files. A line with ### starts a new request.",
    "Replace tea with {{drink}}.",
    "@drink = tea\n### Menu\nGET https://example.test/|tea",
    "@drink = tea\n### Menu\nGET https://example.test/{{drink}}",
    "Press C. Type {{drink}}. Press Esc.",
    request
  )
  t.keys("requests", "Read a reply", "Use # @name menu to name a request.", {
    { "@rest.env", "Pick a test environment.", "test   https://example.test" },
    { ":Slop rest plan menu", "Check the order before sending.", "1   menu   GET https://example.test/…" },
    { "@rest.run", "Run the request under the cursor.", '200 OK   18 ms\n{ "drink": "tea" }' },
    { "@rest.headers", "In the reply window, show the headers.", "Content-Type: application/json" },
    { "@rest.last", "Read the file and run the last request again.", "200 OK   12 ms" },
  })
  t.keys("environments", "Use a test server", "Put named servers in http-client.env.json.", {
    { ":Slop rest env test", "Pick test by name.", "test   https://example.test" },
    { ":Slop rest cookies", "See cookies for this server.", "test   No cookies" },
    { ":Slop rest env none", "Clear the choice.", "No environment selected." },
    { ":Slop rest refresh", "Find new request files.", "tea.http   cups.http" },
  })
  t.keys("chain", "Use one reply in the next request", "Use {{menu.response.body.$.id}} for the id from menu.", {
    {
      "@rest.pick",
      "List requests across the project.",
      "menu   GET /menu\ncup    GET /cups/{{menu.response.body.$.id}}",
    },
    { ":Slop rest plan cup", "See which request must run first.", "1   menu   GET\n2   cup    GET" },
    { ":Slop rest run cup", "Run the chain by name.", "menu: id = 2\ncup: GET /cups/2   200 OK" },
    { ":Slop rest open", "Open the last reply again.", '{ "size": "small" }' },
  })

  t.section("Slop · AI practice")
  t.edit(
    "offline",
    "Turn AI off",
    "This switch also stops active AI requests. Learn still works.",
    "Set enabled to false.",
    "ai = { enabled = |true }",
    "ai = { enabled = false }",
    "Press ciw. Type false. Press Esc."
  )
  t.find(
    "privacy",
    "Check what you share",
    "Slop blocks files such as .env by default. Keep keys out of code.",
    "Pick the setting that reads a key from the environment.",
    'api_key = "paste my key here"\napi_key = "OPENROUTER_API_KEY"\napi_key = false',
    2,
    "Choose the name of the variable. Use j."
  )
  t.keys("provider", "Choose an AI setup", "Practice works offline. Real requests need a provider.", {
    { "@provider.pick", "Open your list of profiles.", "default    Use the settings from setup()" },
    { ":Slop provider default", "Go back to the default profile.", "New requests use your default settings." },
    { ":Slop provider usage", "See today's token use.", "Today    Ask   180 tokens" },
    { "w", "Show the last seven days.", "Week     Ask   920 tokens" },
  })
  t.keys("ask", "Ask about a line", "Check what will be sent first. Use sample data here.", {
    { ":Slop ask preview Why tea?", "Preview the question and its sources.", "tea.lua:8   return tea" },
    { "q", "Close the preview without sending.", "Back in tea.lua." },
    { "@ask.ask", "Open the question box.", "Ask  > _" },
    { "Why tea?<CR>", "Ask why tea is used.", "Tea is the default. See tea.lua:8." },
    { "<CR>", "Jump to the cited line.", "tea.lua:8   return tea" },
    { ":Slop ask followup Who chose it?", "Ask another question about the same code.", "See the change in tea.lua." },
  })
  t.keys("history", "Read a line's history", "Select code first to limit the question.", {
    { ":Slop! ask history", "Preview the commits for this line.", "tea.lua:8    a42cb11    Use tea by default" },
    { "q", "Close the preview.", "tea.lua:8   return tea", true },
    { "@ask.history", "Ask what changed.", "a42cb11 changed water to tea." },
    { "<CR>", "Open the commit under the cursor.", "- return water\n+ return tea" },
    { ":Slop ask quickfix", "List the sources for the answer.", "tea.lua:8" },
  })
  t.find(
    "skills",
    "Give AI a project guide",
    "Name a skill in a prompt. Read its files first.",
    "Pick the project skill named tests.",
    ".nvim/commands.txt\n~/.nvim/skills/tests.md\n.nvim/skills/tests/SKILL.md",
    3,
    "Use the path inside this project. Press j twice."
  )
  t.find(
    "rules",
    "Share a writing rule",
    "Slop reads global rules first. It reads project rules next.",
    "Pick the file for commit titles in this project.",
    "~/.nvim/commit.md\n.nvim/rules.md\n.nvim/commit.md",
    3,
    "Use .nvim/commit.md. Edits and reviews use .nvim/rules.md."
  )
  t.keys("complete", "Use a code suggestion", "Pale text is a suggestion. In a file you use Insert mode.", {
    { "@complete.next", "See the next suggestion.", "return tea()    2/2" },
    { "@complete.prev", "Go back one suggestion.", "return cup()    1/2" },
    { "@complete.accept_line", "Take only the first line.", "return cup()    One line left." },
    { "@complete.accept", "Take the rest.", "return cup()\nend" },
    { "@complete.dismiss", "Dismiss the next suggestion.", "Your text stays the same." },
    { "@complete.toggle", "In Normal mode, turn auto suggestions off.", "Use :Slop complete status to check." },
  })
  t.keys("suggest", "Ask for just a few words", "You can request a suggestion in Insert mode.", {
    { "@complete.trigger", "Ask for a suggestion now.", "return cup()\nend" },
    { "@complete.accept_word", "Take one word.", "return" },
    { "@complete.accept_n_lines", "Choose how many lines to keep.", "How many lines?" },
    { "2", "Take two lines.", "return cup()\nend" },
    { ":Slop complete sources", "In Normal mode, check the last sources.", "tea.lua    cup.lua" },
  })
  t.keys("edit", "Ask for a small change", "Select only the code you want to change.", {
    { "V", "Select one line.", "> local cup = 1" },
    { "@edit.edit", "Open the edit box.", "Edit  > _" },
    { "Use two<C-s>", "Type Use two. Send it with Ctrl-s.", "- local cup = 1\n+ local cup = 2" },
    { "@edit.diff.accept", "Keep this change.", "local cup = 2" },
    { "u", "Undo the edit.", "local cup = 1" },
  })
  t.keys("changes", "Review an edit", "A hunk is one group of changes. Review all before saving.", {
    { "@edit.preset", "Pick a saved instruction.", "Rename variables    2 changes" },
    { "@edit.diff.next", "Go to the next change.", "- brew(tea)\n+ brew(coffee)" },
    { "@edit.diff.reject", "Drop this change.", "brew(tea)    1 change left" },
    { ":Slop edit reviews", "Find edits that still need a decision.", "tea.lua:5    1 change" },
    { "@edit.diff.accept_all", "Keep all remaining changes.", "All changes accepted." },
  })
  t.keys("agents", "Guide an edit", "Use @file to add a file. Use # to pick a preset.", {
    { "@edit.agent", "Choose a helper for edits.", "Edit agent   default" },
    { ":Slop edit Match @cup.lua", "Ask for the same style as cup.lua.", "Reading cup.lua…" },
    { "@edit.cancel", "Stop the edit.", "Edit cancelled." },
    { "@rest.gen", "Start a request from a short description.", "GET /tea   Draft only" },
    { "@rest.fix", "Ask for a fix after a failed request.", "- GET /te\n+ GET /tea" },
    { "@edit.diff.reject_all", "Drop the draft.", "No request was sent." },
  })
  t.keys("review", "Leave a review comment", "Comments stay in memory until you quit.", {
    { "@review.comment", "Comment on the current line.", "Comment  > _" },
    { "Check cups<CR>", "Write Check cups. Save the comment.", "brew(cups)    Check cups" },
    { "@review.next", "Go to the next comment.", "tea.lua:9    Check the size" },
    { "@review.prev", "Return to your comment.", "tea.lua:3    Check cups" },
    { "@review.fix", "Ask for a fix here.", "+ if cups < 1 then return end" },
    { "@edit.diff.accept_all", "Keep the fix. This clears the comment.", "1 comment left.", true },
  })
  t.keys("branch", "Review a branch", "Save first. The review reads files from disk.", {
    { ":Slop review main", "Compare your work with main.", "tea.lua:3   Check cups\ntea.lua:9   Check size" },
    { ":Slop review list", "Open the comments in quickfix.", "1/2   Check cups" },
    { ":Slop review delete", "Remove a comment you disagree with.", "1 comment left." },
    { ":Slop review fix all", "Ask for fixes for the rest.", "Review each edit before saving." },
  })
  t.keys("doc", "Write a doc comment", "Put the cursor in a function. Tree-sitter finds its start.", {
    { "@doc.generate", "Draft a comment for this code.", "+ --- Make a cup of tea.\n  function brew(cups)" },
    { "@edit.diff.accept", "Keep the comment.", "--- Make a cup of tea.", true },
    { ":Slop doc check", "Check parameter names without AI.", "Missing: cups" },
    { "@doc.func", "Update the function comment.", "+ ---@param cups number" },
  })
  t.keys("types", "Document a class", "You can choose which part to describe.", {
    { "@doc.class", "Write about the whole class.", "+ /** A cup for hot drinks. */\n  class Cup {}" },
    { "@edit.diff.accept", "Keep the new comment.", "class Cup {}", true },
    { "@doc.type", "In a type, draft a comment for it.", "+ /** A size in ml. */\n  type Size = number" },
    { ":Slop doc cancel", "Stop a draft while it is still running.", "Draft stopped." },
  })
  t.keys("commit", "Check a commit message", "Git opens a message file. Slop can suggest a title.", {
    { ":Slop commit preview", "Read the staged changes in the prompt.", "tea.lua   + check cup count" },
    { ":Slop commit", "Ask for a draft.", "fix: check cups    1/2" },
    { "@commit.next", "Read the other title.", "fix: reject empty orders    2/2" },
    { "@commit.accept", "Insert this title. Check it before saving.", "fix: reject empty orders" },
    { "@commit.regenerate", "Try a new title.", "fix: check the order size" },
    { "@commit.dismiss", "Return to the title you had.", "fix: reject empty orders" },
  })
end
