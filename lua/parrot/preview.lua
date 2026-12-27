local ui = require("parrot.ui")

local Preview = {}
Preview.__index = Preview

-- Configuration for diff highlighting
local DIFF_ADD_HL = "DiffAdd"
local DIFF_DELETE_HL = "DiffDelete"
local DIFF_CHANGE_HL = "DiffChange"

local uv = vim.uv or vim.loop

local function stop_and_close_timer(timer)
  if timer then
    pcall(function()
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end
    end)
  end
end

--- Creates a new Preview instance
---@param options table Plugin options
---@return Preview
function Preview:new(options)
  local self = setmetatable({}, Preview)
  self.options = options
  self.preview_buf = nil
  self.preview_win = nil
  self.close_fn = nil
  self.apply_fn = nil
  self.reject_fn = nil
  self.quit_fn = nil
  self.auto_apply_timer = nil
  self.countdown_timer = nil
  self.cleanup_augroup = nil
  return self
end

--- Creates a unified diff between old and new content using vim.diff
---@param old_lines table Original lines
---@param new_lines table Modified lines
---@return table Diff lines with metadata
function Preview:create_diff(old_lines, new_lines)
  local diff_lines = {}

  -- Treat single empty string on old side (append/prepend) as pure additions
  if #old_lines == 1 and old_lines[1] == "" and (#new_lines > 1 or (new_lines[1] and new_lines[1] ~= "")) then
    for i, line in ipairs(new_lines) do
      table.insert(diff_lines, {
        type = "add",
        content = string.format("+%s", line),
        old_num = nil,
        new_num = i,
      })
    end
    return diff_lines
  end

  local old_str = table.concat(old_lines, "\n") .. "\n"
  local new_str = table.concat(new_lines, "\n") .. "\n"
  local hunks = vim.diff(old_str, new_str, { result_type = "indices" })

  local old_idx = 1
  local new_idx = 1

  for _, hunk in ipairs(hunks) do
    local start_a, count_a, start_b, count_b = hunk[1], hunk[2], hunk[3], hunk[4]
    local ctx_end_a = count_a > 0 and (start_a - 1) or start_a
    while old_idx <= ctx_end_a and old_idx <= #old_lines and new_idx <= #new_lines do
      table.insert(diff_lines, {
        type = "context",
        content = string.format(" %s", old_lines[old_idx] or ""),
        old_num = old_idx,
        new_num = new_idx,
      })
      old_idx = old_idx + 1
      new_idx = new_idx + 1
    end

    for i = 0, count_a - 1 do
      local idx = start_a + i
      table.insert(diff_lines, {
        type = "delete",
        content = string.format("-%s", old_lines[idx] or ""),
        old_num = idx,
        new_num = nil,
      })
      old_idx = idx + 1
    end

    for i = 0, count_b - 1 do
      local idx = start_b + i
      table.insert(diff_lines, {
        type = "add",
        content = string.format("+%s", new_lines[idx] or ""),
        old_num = nil,
        new_num = idx,
      })
      new_idx = idx + 1
    end
  end

  while old_idx <= #old_lines and new_idx <= #new_lines do
    table.insert(diff_lines, {
      type = "context",
      content = string.format(" %s", old_lines[old_idx] or ""),
      old_num = old_idx,
      new_num = new_idx,
    })
    old_idx = old_idx + 1
    new_idx = new_idx + 1
  end

  return diff_lines
end

--- Applies syntax highlighting to the diff buffer.
--- `line_offset` is the number of header rows above the first diff line. The diff list itself
--- stays dense: storing rows at `i + header` and walking them with ipairs stops at the hole.
---@param buf number Buffer number
---@param diff_lines table Diff lines with metadata
---@param line_offset number|nil Header rows to skip (0-based extmark row is `i + offset - 1`)
function Preview:apply_diff_highlighting(buf, diff_lines, line_offset)
  local ns_id = vim.api.nvim_create_namespace("ParrotPreviewDiff")
  line_offset = line_offset or 0

  for i, diff_line in ipairs(diff_lines) do
    local hl_group = nil
    if diff_line.type == "add" then
      hl_group = DIFF_ADD_HL
    elseif diff_line.type == "delete" then
      hl_group = DIFF_DELETE_HL
    elseif diff_line.type == "change" then
      hl_group = DIFF_CHANGE_HL
    end

    if hl_group then
      local row = i + line_offset - 1
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
      -- end_col -1 is out of range; highlight the bytes that are actually on the row
      if #line > 0 then
        vim.api.nvim_buf_set_extmark(buf, ns_id, row, 0, {
          end_col = #line,
          hl_group = hl_group,
        })
      end
    end
  end
end

--- Shows the preview window with diff content
---@param old_content string Original content
---@param new_content string Modified content
---@param target_type string Type of operation (rewrite, append, prepend)
---@param apply_callback function Function to call when applying changes
---@param reject_callback function Function to call when rejecting changes
---@param filename string|nil Optional filename to display in header
---@param start_line number|nil Optional start line number
---@param end_line number|nil Optional end line number
---@param quit_callback function|nil Optional function to call when quitting (defaults to reject)
function Preview:show_diff_preview(
  old_content,
  new_content,
  target_type,
  apply_callback,
  reject_callback,
  filename,
  start_line,
  end_line,
  quit_callback
)
  if not self.options.enable_preview_mode then
    -- Preview disabled, apply changes directly
    apply_callback()
    return
  end

  local old_lines = vim.split(old_content, "\n")
  local new_lines = vim.split(new_content, "\n")
  local diff_lines = self:create_diff(old_lines, new_lines)

  -- Prepare diff content for display
  local diff_content = {}

  -- Create header with filename and line range if available
  local file_info = ""
  if filename then
    file_info = string.format("File: %s", filename)
    if start_line and end_line then
      if start_line == end_line then
        file_info = file_info .. string.format(" (line %d)", start_line)
      else
        file_info = file_info .. string.format(" (lines %d-%d)", start_line, end_line)
      end
    end
  end

  local header = {
    string.format("=== %s Preview ===", target_type:upper()),
    file_info ~= "" and file_info or string.format("Lines: %d -> %d", #old_lines, #new_lines),
    "",
    "Actions: [a]pply, [r]eject, [q]uit",
    "───────────────────────────────────",
    "",
  }

  vim.list_extend(diff_content, header)
  for _, diff_line in ipairs(diff_lines) do
    table.insert(diff_content, diff_line.content)
  end

  -- Calculate window size
  local editor_width = vim.api.nvim_get_option_value("columns", {})
  local editor_height = vim.api.nvim_get_option_value("lines", {})
  local width = math.min(self.options.preview_max_width or 120, editor_width - 4)
  local height = math.min(self.options.preview_max_height or 30, math.max(#diff_content + 2, editor_height - 8))

  -- Create preview buffer and window
  self.preview_buf, self.preview_win, self.close_fn = ui.create_popup(
    nil,
    "Parrot Preview - " .. target_type,
    function(w, h)
      return width, height, math.floor((h - height) / 2), math.floor((w - width) / 2)
    end,
    { on_leave = false, escape = true, persist = false },
    { border = self.options.preview_border or "rounded" }
  )

  -- Set buffer content and options
  vim.api.nvim_buf_set_lines(self.preview_buf, 0, -1, false, diff_content)
  vim.api.nvim_set_option_value("modifiable", false, { buf = self.preview_buf })
  vim.api.nvim_set_option_value("readonly", true, { buf = self.preview_buf })
  vim.api.nvim_set_option_value("filetype", "diff", { buf = self.preview_buf })

  -- Apply diff highlighting below the header. Keep diff_lines dense so ipairs visits every row.
  self:apply_diff_highlighting(self.preview_buf, diff_lines, #header)

  -- Store callbacks
  self.apply_fn = apply_callback
  self.reject_fn = reject_callback
  self.quit_fn = quit_callback

  -- Set up keymaps and window/buffer close cleanup
  self:setup_preview_keymaps()
  self:setup_close_autocmds()

  -- Auto-apply timer if enabled
  if self.options.preview_auto_apply and (self.options.preview_timeout or 0) > 0 then
    self.auto_apply_timer = uv.new_timer()
    self.auto_apply_timer:start(
      self.options.preview_timeout,
      0,
      vim.schedule_wrap(function()
        self:apply_changes()
      end)
    )
    self:show_countdown()
  end
end

--- Cancels timers and cleans up if the user closes the preview with :q or :bw.
function Preview:setup_close_autocmds()
  if not self.preview_buf or not vim.api.nvim_buf_is_valid(self.preview_buf) then
    return
  end
  self.cleanup_augroup = vim.api.nvim_create_augroup("ParrotPreviewCleanup_" .. tostring(self.preview_buf), {
    clear = true,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "WinClosed" }, {
    group = self.cleanup_augroup,
    buffer = self.preview_buf,
    once = true,
    callback = function()
      self:cleanup()
    end,
  })
end

--- Shows countdown for auto-apply
function Preview:show_countdown()
  if not self.auto_apply_timer or not self.preview_buf then
    return
  end

  local remaining = self.options.preview_timeout
  self.countdown_timer = uv.new_timer()

  self.countdown_timer:start(
    0,
    1000,
    vim.schedule_wrap(function()
      remaining = remaining - 1000
      if remaining <= 0 or not self.preview_buf or not vim.api.nvim_buf_is_valid(self.preview_buf) then
        stop_and_close_timer(self.countdown_timer)
        self.countdown_timer = nil
        return
      end

      -- Update header with countdown
      local countdown_line =
        string.format("Auto-apply in %ds... [a]pply now, [r]eject, [q]uit", math.ceil(remaining / 1000))
      vim.api.nvim_set_option_value("modifiable", true, { buf = self.preview_buf })
      vim.api.nvim_buf_set_lines(self.preview_buf, 3, 4, false, { countdown_line })
      vim.api.nvim_set_option_value("modifiable", false, { buf = self.preview_buf })
    end)
  )
end

--- Sets up keyboard shortcuts for the preview window
function Preview:setup_preview_keymaps()
  local opts = { noremap = true, silent = true, buffer = self.preview_buf }

  -- Apply changes
  vim.keymap.set("n", "a", function()
    self:apply_changes()
  end, opts)
  vim.keymap.set("n", "<CR>", function()
    self:apply_changes()
  end, opts)

  -- Reject changes
  vim.keymap.set("n", "r", function()
    self:reject_changes()
  end, opts)
  vim.keymap.set("n", "<BS>", function()
    self:reject_changes()
  end, opts)

  -- Quit/close preview
  vim.keymap.set("n", "q", function()
    self:close_preview()
  end, opts)
  vim.keymap.set("n", "<Esc>", function()
    self:close_preview()
  end, opts)
  vim.keymap.set("n", "<C-c>", function()
    self:close_preview()
  end, opts)
end

--- Applies the changes and closes the preview
function Preview:apply_changes()
  local apply_fn = self.apply_fn
  self:cleanup()
  if apply_fn then
    apply_fn()
  end
end

--- Rejects the changes and closes the preview
function Preview:reject_changes()
  local reject_fn = self.reject_fn
  self:cleanup()
  if reject_fn then
    reject_fn()
  end
end

--- Closes the preview without applying changes
function Preview:close_preview()
  local quit_fn = self.quit_fn
  local reject_fn = self.reject_fn
  self:cleanup()
  if quit_fn then
    quit_fn()
  elseif reject_fn then
    reject_fn()
  end
end

--- Cleans up timers and closes preview window
function Preview:cleanup()
  stop_and_close_timer(self.auto_apply_timer)
  self.auto_apply_timer = nil

  stop_and_close_timer(self.countdown_timer)
  self.countdown_timer = nil

  if self.cleanup_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.cleanup_augroup)
    self.cleanup_augroup = nil
  end

  local close_fn = self.close_fn
  -- Reset state before closing window so re-entrant close events are no-ops
  self.preview_buf = nil
  self.preview_win = nil
  self.close_fn = nil
  self.apply_fn = nil
  self.reject_fn = nil
  self.quit_fn = nil

  if close_fn then
    pcall(close_fn)
  end
end

return Preview
