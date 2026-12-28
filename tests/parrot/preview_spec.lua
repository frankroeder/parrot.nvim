local Preview = require("parrot.preview")
local PreviewResponseHandler = require("parrot.preview_response_handler")
local Queries = require("parrot.queries")

describe("preview diff highlighting", function()
  it("highlights diff rows below the header instead of stopping at the ipairs hole", function()
    local preview = Preview:new({
      enable_preview_mode = true,
      preview_auto_apply = false,
      preview_timeout = 0,
      preview_border = "rounded",
    })
    preview:show_diff_preview("old line", "new line", "rewrite", function() end, function() end, "file.lua", 1, 1)

    local ns = vim.api.nvim_create_namespace("ParrotPreviewDiff")
    local marks = vim.api.nvim_buf_get_extmarks(preview.preview_buf, ns, 0, -1, {})
    -- header is 6 rows; a one-line change is a delete plus an add under it
    assert.is_true(#marks >= 2)
    for _, mark in ipairs(marks) do
      assert.is_true(mark[2] >= 6)
    end

    preview:cleanup()
  end)

  it("keeps unchanged lines below an insertion as context instead of marking everything changed", function()
    local preview = Preview:new({})
    local diff = preview:create_diff({ "a", "b", "c" }, { "inserted", "a", "b", "c" })
    local adds, deletes, contexts = 0, 0, 0
    for _, row in ipairs(diff) do
      if row.type == "add" then
        adds = adds + 1
      elseif row.type == "delete" then
        deletes = deletes + 1
      elseif row.type == "context" then
        contexts = contexts + 1
      end
    end
    assert.are.equal(1, adds)
    assert.are.equal(0, deletes)
    assert.are.equal(3, contexts)
  end)

  it("cancels auto-apply and countdown timers on :q and early apply", function()
    local applied = 0
    local preview = Preview:new({
      enable_preview_mode = true,
      preview_auto_apply = true,
      preview_timeout = 200,
      preview_border = "rounded",
    })
    local quit_calls = 0
    preview:show_diff_preview("old", "new", "rewrite", function()
      applied = applied + 1
    end, function() end, "file.lua", 1, 1, function()
      quit_calls = quit_calls + 1
    end)

    assert.is_not_nil(preview.auto_apply_timer)
    assert.is_not_nil(preview.countdown_timer)

    -- Closing the preview window with :close should cancel timers and prevent auto-apply
    vim.api.nvim_win_close(preview.preview_win, true)
    vim.wait(300, function()
      return false
    end, 20)
    assert.are.equal(0, applied)
    assert.are.equal(1, quit_calls)
    assert.is_nil(preview.auto_apply_timer)
    assert.is_nil(preview.countdown_timer)

    -- Early apply should also stop countdown timer cleanly
    preview:show_diff_preview("old", "new", "rewrite", function()
      applied = applied + 1
    end, function() end, "file.lua", 1, 1)
    preview:apply_changes()
    assert.are.equal(1, applied)
    assert.is_nil(preview.auto_apply_timer)
    assert.is_nil(preview.countdown_timer)
  end)
end)

describe("preview_response_handler", function()
  it("strips code fences with symbol language tags and trailing newlines", function()
    assert.are.equal("int x = 1;", PreviewResponseHandler.strip_code_fences("```c++\nint x = 1;\n```\n"))
    assert.are.equal("var y = 2;", PreviewResponseHandler.strip_code_fences("\n```c#\nvar y = 2;\n```\n\n"))
    assert.are.equal("@interface Foo", PreviewResponseHandler.strip_code_fences("```objective-c\n@interface Foo\n```"))
  end)

  it("tracks line drift via extmarks when edits happen above the selection", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line 1", "target a", "target b", "line 4" })
    local queries = Queries:new()
    local handler = PreviewResponseHandler:new(
      queries,
      buf,
      nil,
      "rewrite",
      2,
      3,
      "",
      { enable_preview_mode = false }
    )
    handler.response = "replaced a\nreplaced b"

    -- User inserts two lines above the target selection while waiting
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "new top 1", "new top 2" })

    local applied = handler:apply_changes()
    assert.is_true(applied)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.are.same({ "new top 1", "new top 2", "line 1", "replaced a", "replaced b", "line 4" }, lines)

    -- Also tracks line-1 selections when lines are prepended at row 0
    local h1 = PreviewResponseHandler:new(queries, buf, nil, "rewrite", 1, 1, "", { enable_preview_mode = false })
    h1.response = "updated top"
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "header" })
    assert.is_true(h1:apply_changes())
    assert.are.same({ "header", "updated top" }, vim.api.nvim_buf_get_lines(buf, 0, 2, false))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("refuses to clobber target lines if the user edited them before applying", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line 1", "target a", "target b", "line 4" })
    local queries = Queries:new()
    local handler = PreviewResponseHandler:new(
      queries,
      buf,
      nil,
      "rewrite",
      2,
      3,
      "",
      { enable_preview_mode = false }
    )
    handler.response = "replaced"

    -- User edits the target line itself
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "user manual edit" })

    local applied = handler:apply_changes()
    assert.is_false(applied)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.are.same({ "line 1", "user manual edit", "target b", "line 4" }, lines)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
