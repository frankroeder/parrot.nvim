local utils = require("parrot.utils")
local logger = require("parrot.logger")
local Preview = require("parrot.preview")

local TARGET_NS = vim.api.nvim_create_namespace("ParrotPreviewTarget")

--- Strips outer markdown code fences (including symbol language tags like c++, c#, objective-c)
--- and surrounding whitespace from a model response.
---@param text string
---@return string
local function strip_code_fences(text)
  local trimmed = text:gsub("^%s+", ""):gsub("%s+$", "")
  local inner = trimmed:match("^```[^\r\n]*\r?\n(.*)\r?\n```$")
  if inner then
    trimmed = inner
  elseif trimmed:match("^```[^\r\n]*\r?\n```$") then
    trimmed = ""
  end
  return trimmed:gsub("^%s+", ""):gsub("%s+$", "")
end

---@class PreviewResponseHandler
---@field buffer number
---@field window number
---@field target_type string
---@field start_line number
---@field end_line number
---@field original_content string
---@field prefix string
---@field response string
---@field queries table
---@field preview Preview
---@field options table
---@field spinner any
---@field chat_handler table
---@field params table
---@field model_obj table
---@field template string
---@field start_mark_id number|nil
---@field end_mark_id number|nil
---@field initial_changedtick number|nil
local PreviewResponseHandler = {}
PreviewResponseHandler.__index = PreviewResponseHandler
PreviewResponseHandler.strip_code_fences = strip_code_fences

--- Creates a new PreviewResponseHandler
---@param queries table
---@param buffer number
---@param window number
---@param target_type string Type of operation (rewrite, append, prepend)
---@param start_line number
---@param end_line number
---@param prefix string
---@param options table Plugin options
---@param spinner any|nil Optional spinner for progress tracking
---@param chat_handler table|nil Reference to ChatHandler for edit functionality
---@param params table|nil Original command params for edit functionality
---@param model_obj table|nil Model object for edit functionality
---@param template string|nil Template for edit functionality
---@return PreviewResponseHandler
function PreviewResponseHandler:new(
  queries,
  buffer,
  window,
  target_type,
  start_line,
  end_line,
  prefix,
  options,
  spinner,
  chat_handler,
  params,
  model_obj,
  template
)
  local self = setmetatable({}, PreviewResponseHandler)
  self.buffer = buffer
  self.window = window
  self.target_type = target_type
  self.start_line = start_line
  self.end_line = end_line
  self.prefix = prefix or ""
  self.response = ""
  self.queries = queries
  self.options = options
  self.spinner = spinner -- Optional spinner for progress tracking
  self.preview = Preview:new(options)
  self.chat_handler = chat_handler -- Reference to ChatHandler for edit functionality
  self.params = params -- Original command params for edit functionality
  self.model_obj = model_obj -- Model object for edit functionality
  self.template = template -- Template for edit functionality

  -- Capture original content for diff and place extmarks to track line drift
  self:capture_original_content()
  self:place_target_marks()

  return self
end

--- Places extmarks on the source buffer so edits above the selection shift the target range safely.
function PreviewResponseHandler:place_target_marks()
  if not self.buffer or not vim.api.nvim_buf_is_valid(self.buffer) then
    return
  end
  self.initial_changedtick = vim.api.nvim_buf_get_changedtick(self.buffer)
  local line_count = vim.api.nvim_buf_line_count(self.buffer)
  if line_count == 0 then
    return
  end
  local start_row = math.max(0, math.min(self.start_line - 1, line_count - 1))
  local end_row = math.max(start_row, math.min(self.end_line - 1, line_count - 1))
  local end_line_text = vim.api.nvim_buf_get_lines(self.buffer, end_row, end_row + 1, false)[1] or ""

  self.start_mark_id = vim.api.nvim_buf_set_extmark(self.buffer, TARGET_NS, start_row, 0, {
    right_gravity = false,
  })
  self.end_mark_id = vim.api.nvim_buf_set_extmark(self.buffer, TARGET_NS, end_row, #end_line_text, {
    right_gravity = true,
  })
end

--- Removes target tracking extmarks from the source buffer.
function PreviewResponseHandler:clear_target_marks()
  if not self.buffer or not vim.api.nvim_buf_is_valid(self.buffer) then
    self.start_mark_id = nil
    self.end_mark_id = nil
    return
  end
  if self.start_mark_id then
    pcall(vim.api.nvim_buf_del_extmark, self.buffer, TARGET_NS, self.start_mark_id)
    self.start_mark_id = nil
  end
  if self.end_mark_id then
    pcall(vim.api.nvim_buf_del_extmark, self.buffer, TARGET_NS, self.end_mark_id)
    self.end_mark_id = nil
  end
end

--- Resolves the current 1-based start and end lines using extmarks if available.
---@return number|nil start_line, number|nil end_line
function PreviewResponseHandler:resolve_target_range()
  if not self.buffer or not vim.api.nvim_buf_is_valid(self.buffer) then
    return nil, nil
  end
  if self.start_mark_id and self.end_mark_id then
    local s = vim.api.nvim_buf_get_extmark_by_id(self.buffer, TARGET_NS, self.start_mark_id, {})
    local e = vim.api.nvim_buf_get_extmark_by_id(self.buffer, TARGET_NS, self.end_mark_id, {})
    if #s == 0 or #e == 0 then
      return nil, nil
    end
    local cur_start = s[1] + 1
    local cur_end = e[1] + 1
    if cur_end < cur_start then
      return nil, nil
    end
    return cur_start, cur_end
  end
  return self.start_line, self.end_line
end

--- Captures the original content that will be modified
function PreviewResponseHandler:capture_original_content()
  if self.target_type == "rewrite" then
    local lines = vim.api.nvim_buf_get_lines(self.buffer, self.start_line - 1, self.end_line, false)
    self.original_content = table.concat(lines, "\n")
  else
    -- append and prepend only add lines, so nothing is being replaced
    self.original_content = ""
  end
end

--- The response split into lines, each carrying the selection's indentation
---@return table
function PreviewResponseHandler:prefixed_lines()
  return vim.tbl_map(function(line)
    return self.prefix .. line
  end, vim.split(self.response, "\n"))
end

--- Handles a chunk of response
---@param qid any
---@param chunk string
function PreviewResponseHandler:handle_chunk(qid, chunk)
  local qt = self.queries:get(qid)
  if not qt or not vim.api.nvim_buf_is_valid(self.buffer) then
    return
  end

  -- Check if query was cancelled
  if qt.cancelled then
    -- For preview, we don't show the preview if cancelled
    logger.debug("PreviewResponseHandler: Query cancelled, aborting preview")
    return
  end

  if chunk and chunk ~= "" then
    self.response = self.response .. chunk
    qt.response = self.response

    -- Update spinner progress if available
    if self.spinner then
      self.spinner:update_progress(#chunk)
    end
  end
end

--- Shows the preview and handles user decision
function PreviewResponseHandler:show_preview()
  if not vim.api.nvim_buf_is_valid(self.buffer) then
    self:clear_target_marks()
    return
  end

  local new_content = self:prepare_new_content()
  local cur_start, cur_end = self:resolve_target_range()

  -- Get filename from buffer
  local filename = vim.api.nvim_buf_get_name(self.buffer)
  if filename and filename ~= "" then
    -- Get relative path if possible
    local cwd = vim.fn.getcwd()
    if filename:sub(1, #cwd) == cwd then
      filename = filename:sub(#cwd + 2) -- Remove cwd + separator
    end
  end

  self.preview:show_diff_preview(
    self.original_content,
    new_content,
    self.target_type,
    function()
      self:apply_changes()
    end,
    function()
      self:reject_changes()
    end,
    filename,
    cur_start or self.start_line,
    cur_end or self.end_line,
    function()
      self:quit_changes()
    end
  )
end

--- Prepares the new content based on target type
---@return string
function PreviewResponseHandler:prepare_new_content()
  return table.concat(self:prefixed_lines(), "\n")
end

--- Applies the changes to the buffer
---@return boolean applied
function PreviewResponseHandler:apply_changes()
  if not vim.api.nvim_buf_is_valid(self.buffer) then
    self:clear_target_marks()
    logger.warning("PreviewResponseHandler: target buffer is no longer valid")
    return false
  end

  local cur_start, cur_end = self:resolve_target_range()
  if not cur_start or not cur_end then
    self:clear_target_marks()
    logger.warning("Target range is no longer valid; aborting preview apply to avoid clobbering edits")
    return false
  end

  if self.target_type == "rewrite" and self.initial_changedtick then
    local now_tick = vim.api.nvim_buf_get_changedtick(self.buffer)
    if now_tick ~= self.initial_changedtick then
      local current_lines = vim.api.nvim_buf_get_lines(self.buffer, cur_start - 1, cur_end, false)
      if table.concat(current_lines, "\n") ~= self.original_content then
        self:clear_target_marks()
        logger.warning("Target lines changed since request started; aborting preview apply to avoid clobbering edits")
        return false
      end
    end
  end

  self.start_line = cur_start
  self.end_line = cur_end

  logger.debug("PreviewResponseHandler: Applying changes", {
    target_type = self.target_type,
    start_line = cur_start,
    end_line = cur_end,
    response_length = #self.response,
  })

  local lines = self:prefixed_lines()

  -- rewrite replaces the selection; append/prepend insert at an edge
  local from, to, cursor
  if self.target_type == "rewrite" then
    from, to = cur_start - 1, cur_end
    cursor = cur_start + #lines - 1
  elseif self.target_type == "append" then
    from, to = cur_end, cur_end
    cursor = cur_end + #lines
  elseif self.target_type == "prepend" then
    from, to = cur_start - 1, cur_start - 1
    cursor = cur_start + #lines - 1
  else
    self:clear_target_marks()
    logger.error("PreviewResponseHandler: unknown target_type", { target_type = self.target_type })
    return false
  end

  vim.api.nvim_buf_set_lines(self.buffer, from, to, false, lines)
  self:clear_target_marks()
  if self.window and vim.api.nvim_win_is_valid(self.window) then
    utils.cursor_to_line(cursor, self.buffer, self.window)
  end

  -- Record applied buffer state so :PrtRetry / :PrtEdit only undo applied edits
  if self.chat_handler and self.chat_handler.history then
    self.chat_handler.history.last_applied_buf = self.buffer
    self.chat_handler.history.last_applied_tick = vim.api.nvim_buf_get_changedtick(self.buffer)
  end

  -- Fire completion event
  vim.cmd("doautocmd User PrtPreviewApplied")
  return true
end

--- Rejects the changes and prompts for edit
function PreviewResponseHandler:reject_changes()
  local cur_start, cur_end = self:resolve_target_range()
  self:clear_target_marks()
  logger.debug("PreviewResponseHandler: Changes rejected")

  -- If we have chat_handler reference, implement edit functionality like PrtEdit
  if self.chat_handler and self.params and self.model_obj and self.template then
    -- Set up the parameters for re-prompting
    local edit_params = vim.deepcopy(self.params)
    edit_params.line1 = cur_start or self.start_line
    edit_params.line2 = cur_end or self.end_line
    edit_params.range = 2

    -- Get the target from the target_type
    local ui = require("parrot.ui")
    local target = ui.inline_targets[self.target_type] or ui.Target.rewrite

    -- Get the last command from history
    local last_command = self.chat_handler.history.last_command or ""

    -- Use the same input method as PrtEdit
    local input_function = self.options.user_input_ui == "buffer" and require("parrot.ui").input
      or self.options.user_input_ui == "native" and vim.ui.input

    if input_function then
      input_function({ prompt = "🤖 Edit ~ ", default = last_command }, function(input)
        if not input or input == "" or input:match("^%s*$") then
          return
        end
        -- Update the history with the new command
        self.chat_handler.history.last_command = input
        -- Re-execute the prompt with the edited command
        self.chat_handler:prompt(edit_params, target, self.model_obj, nil, self.template, false)
      end)
    else
      logger.error("Invalid user input ui option: " .. self.options.user_input_ui)
    end
  else
    -- Fallback to simple rejection
    logger.warning("Edit functionality not available - missing chat_handler context")
  end

  vim.cmd("doautocmd User PrtPreviewRejected")
end

--- Quits the preview without any prompts or actions
function PreviewResponseHandler:quit_changes()
  self:clear_target_marks()
  logger.debug("PreviewResponseHandler: Preview quit")
  vim.cmd("doautocmd User PrtPreviewQuit")
end

--- Creates a handler function for the response processing
---@return function
function PreviewResponseHandler:create_handler()
  return vim.schedule_wrap(function(qid, chunk)
    self:handle_chunk(qid, chunk)
  end)
end

--- Creates a completion handler that shows the preview
---@return function
function PreviewResponseHandler:create_completion_handler()
  return vim.schedule_wrap(function(qid)
    -- Check if cancelled or errored before showing preview
    local qt = self.queries:get(qid)
    if qt and (qt.cancelled or qt.error_occurred) then
      self:clear_target_marks()
      logger.debug("PreviewResponseHandler: Completion cancelled or errored, not showing preview")
      return
    end

    -- Clean up the response (remove code fences, etc.)
    self.response = strip_code_fences(self.response)

    if self.response == "" then
      self:clear_target_marks()
      logger.warning("No content generated for preview")
      self:reject_changes()
      return
    end

    self:show_preview()
  end)
end

return PreviewResponseHandler
