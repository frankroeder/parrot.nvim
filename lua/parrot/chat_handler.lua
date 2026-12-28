local utils = require("parrot.utils")
local futils = require("parrot.file_utils")
local logger = require("parrot.logger")
local Pool = require("parrot.pool")
local Queries = require("parrot.queries")
local State = require("parrot.state")
local chatutils = require("parrot.chat_utils")
local ui = require("parrot.ui")
local init_provider = require("parrot.provider").init_provider
local Spinner = require("parrot.spinner")
local ResponseHandler = require("parrot.response_handler")
local PreviewResponseHandler = require("parrot.preview_response_handler")
local insert_contexts = require("parrot.context").insert_contexts
local Placeholders = require("parrot.placeholders")
local Conversation = require("parrot.conversation")
local Picker = require("parrot.picker")

local ChatHandler = {}

ChatHandler.__index = ChatHandler

--- Strips blank lines and a surrounding markdown fence from a written response.
---@param buf number # buffer the response was written into
---@param fl number # 0-based first line of the response
---@param ll number # 0-based last line of the response
---@return number, number # the adjusted first and last line
local function trim_response(buf, fl, ll)
  local flc, llc
  -- remove empty lines from the start and end of the response
  while true do
    flc = vim.api.nvim_buf_get_lines(buf, fl, fl + 1, false)[1]
    llc = vim.api.nvim_buf_get_lines(buf, ll, ll + 1, false)[1]

    if not flc or not llc then
      break
    end

    local flm = flc:match("%S")
    local llm = llc:match("%S")

    -- break loop if both lines contain non-whitespace characters or lines are equal
    if (flm and llm) or fl >= ll then
      break
    end

    utils.undojoin(buf)
    if not flm then
      vim.api.nvim_buf_set_lines(buf, fl, fl + 1, false, {})
    else
      vim.api.nvim_buf_set_lines(buf, ll, ll + 1, false, {})
    end
    ll = ll - 1
  end

  -- if fl and ll start with triple backticks, remove these lines
  if flc and llc and flc:match("^%s*```") and llc:match("^%s*```") then
    utils.undojoin(buf)
    vim.api.nvim_buf_set_lines(buf, fl, fl + 1, false, {})
    utils.undojoin(buf)
    vim.api.nvim_buf_set_lines(buf, ll - 1, ll, false, {})
    ll = ll - 2
  end

  return fl, ll
end

function ChatHandler:new(options, providers, available_providers, available_models, cmd)
  local state = State:new(options.state_dir)
  state:refresh(available_providers, available_models)
  return setmetatable({
    options = options,
    providers = providers,
    available_providers = available_providers,
    available_models = available_models,
    cmd = cmd,
    current_provider = {
      chat = nil,
      command = nil,
    },
    commands = {},
    queries = Queries:new(),
    pool = Pool:new(),
    _toggle = {},
    _toggle_kind = {
      unknown = 0,
      chat = 1,
      popup = 2,
      context = 3,
    },
    _plugin_name = "parrot.nvim",
    _chat_usage = {},
    state = state,
    history = {
      last_selection = nil,
      last_command = nil,
      last_line1 = nil,
      last_line2 = nil,
    },
    has_completion = require("parrot.completion"),
  }, self)
end

-- Retrieves status information about the current buffer.
---@return table { is_chat = boolean, prov = table | nil, model = string, usage = table | nil }
function ChatHandler:get_status_info()
  local buf = vim.api.nvim_get_current_buf()
  local file_name = vim.api.nvim_buf_get_name(buf)
  local is_chat = utils.is_chat(buf, file_name, self.options.chat_dir)
  local model_obj = self:get_model(is_chat and "chat" or "command")
  return {
    is_chat = is_chat,
    prov = self.current_provider,
    model = model_obj.name,
    usage = is_chat and self:get_chat_usage(file_name) or nil,
  }
end

--- Sets the current provider for chat or command.
---@param selected_prov string Selected provider name.
---@param is_chat boolean True for chat provider, false for command provider.
function ChatHandler:set_provider(selected_prov, is_chat)
  -- Ensure params table exists for this provider
  local provider_config = self.providers[selected_prov]
  local _prov = init_provider(provider_config)
  self.current_provider[is_chat and "chat" or "command"] = _prov
  self.state:set_provider(_prov.name, is_chat)

  self.state:refresh(self.available_providers, self.available_models)
  self:prepare_commands()
end

function ChatHandler:get_provider(is_chat)
  local current_prov = self.current_provider[is_chat and "chat" or "command"]
  if not current_prov then
    local prov = self.state:get_provider(is_chat)
    if not prov then
      logger.error(string.format("No provider found for %s", is_chat and "chat" or "command"))
      return nil
    end
    self:set_provider(prov, is_chat)
    current_prov = self.current_provider[is_chat and "chat" or "command"]
  end
  return current_prov
end

--- Retrieves the current provider for chat or command.
---@return table | nil Provider table or nil if not found.
function ChatHandler:buf_handler()
  local gid = utils.create_augroup("PrtBufHandler", { clear = true })

  utils.autocmd({ "BufEnter" }, nil, function(event)
    local buf = event.buf

    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end

    local file_name = vim.api.nvim_buf_get_name(buf)

    self:prep_chat(buf, file_name)
    self:prep_context(buf, file_name)
  end, gid)
end

--- Binds a chat file to the current project when an ACP agent answers chats (see parrot.acp.sessions).
---@param file_name string
function ChatHandler:bind_acp_chat(file_name)
  if self:get_provider(true).type == "acp" then
    require("parrot.acp.sessions").bind_chat_project_cwd(self.state, file_name)
  end
end

function ChatHandler:prep_chat(buf, file_name)
  if not utils.is_chat(buf, file_name, self.options.chat_dir) then
    return
  end

  if buf ~= vim.api.nvim_get_current_buf() then
    return
  end

  chatutils.prep_md(buf)

  -- setup chat specific commands; a shortcut set to `false` is not mapped
  local range_commands = {
    { command = "ChatRespond", key = self.options.chat_shortcut_respond, comment = "Parrot Chat Respond" },
    { command = "ChatNew", key = self.options.chat_shortcut_new, comment = "Parrot Chat New" },
  }
  for _, rc in ipairs(range_commands) do
    local cmd = self.options.cmd_prefix .. rc.command .. "<cr>"
    for _, mode in ipairs(rc.key and rc.key.modes or {}) do
      if mode == "n" or mode == "i" then
        utils.set_keymap({ buf }, mode, rc.key.shortcut, function()
          vim.api.nvim_command(self.options.cmd_prefix .. rc.command)
          -- go to normal mode
          vim.api.nvim_command("stopinsert")
          utils.feedkeys("<esc>", "xn")
        end, rc.comment)
      else
        utils.set_keymap({ buf }, mode, rc.key.shortcut, ":<C-u>'<,'>" .. cmd, rc.comment)
      end
    end
  end

  local ds = self.options.chat_shortcut_delete
  if ds then
    utils.set_keymap({ buf }, ds.modes, ds.shortcut, function()
      self:chat_delete()
    end, "Parrot Chat Delete")
  end

  local ss = self.options.chat_shortcut_stop
  if ss then
    utils.set_keymap({ buf }, ss.modes, ss.shortcut, function()
      self:stop()
    end, "Parrot Chat Stop")
  end

  -- remember last opened chat file
  self.state:set_last_chat(file_name)
  self:bind_acp_chat(file_name)
  self.state:refresh(self.available_providers, self.available_models)
end

---@param buf number Buffer number.
---@param file_name string Name of the context file.
function ChatHandler:prep_context(buf, file_name)
  if not utils.ends_with(file_name, ".parrot.md") then
    return
  end

  if buf ~= vim.api.nvim_get_current_buf() then
    return
  end

  chatutils.prep_md(buf)
end

---@param kind number # kind of toggle
---@return boolean # true if toggle was closed
function ChatHandler:toggle_close(kind)
  if
    self._toggle[kind]
    and self._toggle[kind].win
    and self._toggle[kind].buf
    and self._toggle[kind].close
    and vim.api.nvim_win_is_valid(self._toggle[kind].win)
    and vim.api.nvim_buf_is_valid(self._toggle[kind].buf)
    and vim.api.nvim_win_get_buf(self._toggle[kind].win) == self._toggle[kind].buf
  then
    if #vim.api.nvim_list_wins() == 1 then
      logger.warning("Can't close the last window.")
    else
      self._toggle[kind].close()
      self._toggle[kind] = nil
    end
    return true
  end
  self._toggle[kind] = nil
  return false
end

---@param kind number # kind of toggle
---@param toggle table # table containing `win`, `buf`, and `close` information
function ChatHandler:toggle_add(kind, toggle)
  self._toggle[kind] = toggle
end

---@param kind string # string representation of the toggle kind
---@return number # numeric kind of the toggle
function ChatHandler:toggle_resolve(kind)
  kind = kind:lower()
  if kind == "chat" then
    return self._toggle_kind.chat
  elseif kind == "popup" then
    return self._toggle_kind.popup
  elseif kind == "context" then
    return self._toggle_kind.context
  end
  logger.warning("Unknown toggle kind: " .. kind)
  return self._toggle_kind.unknown
end

--- Retrieves the model information based on the model type.
---@param model_type string "chat" or "command".
---@return table { name, system_prompt, provider }
function ChatHandler:get_model(model_type)
  local prov = self:get_provider(model_type == "chat")
  if not prov then
    logger.error("Provider not available for model type: " .. model_type)
    return {}
  end
  local model = self.state:get_model(prov.name, model_type)
  local system_prompt = self.options.system_prompt[model_type] or ""
  return {
    name = model,
    system_prompt = system_prompt,
    provider = prov,
  }
end

-- creates prompt commands for each target
function ChatHandler:prepare_commands()
  for name, target in pairs(ui.Target) do
    -- uppercase first letter
    local command = name:gsub("^%l", string.upper)

    local cmd = function(params)
      local model_obj = self:get_model(target == ui.Target.popup and "chat" or "command")
      local template = self.options.template_command
      if params.range == 2 then
        local key = ui.template_key_for_target(target)
        template = (key and self.options[key]) or self.options.template_selection
      end
      local cmd_prefix = Placeholders:render_from_list(
        self.options.command_prompt_prefix_template,
        { ["{{llm}}"] = (self:get_model("command").name or "") }
      )
      self:prompt(params, target, model_obj, cmd_prefix, utils.trim(template), true)
    end
    self.commands[command] = command
    self:addCommand(command, function(params)
      cmd(params)
    end)
  end
end

function ChatHandler:addCommand(command, cmd)
  self[command] = function(self, params)
    cmd(params)
  end
end

-- Command to output a Neovim command to the commandline
function ChatHandler:Cmd(params)
  local model_obj = self:get_model("command")
  local template = self.options.template_nvim_cmd

  local callback = function(command)
    if not command or command == "" then
      return
    end

    -- Prepare messages
    local conversation = Conversation:new()
    local sys_placeholders = Placeholders:new(model_obj.system_prompt, command, "", "", "", nil, nil)
    local sys_prompt = sys_placeholders:return_render() or ""
    if sys_prompt ~= "" then
      conversation:add_system_message(sys_prompt)
    end

    local user_placeholders = Placeholders:new(template, command, "", "", "", "", "")
    local user_prompt = user_placeholders:return_render()
    conversation:add_user_message(user_prompt)

    -- Call the model
    local spinner = nil
    if self.options.enable_spinner then
      spinner = Spinner:new(self.options.spinner_type)
      spinner:start("calling API...", false) -- No progress tracking for short command generation
    end

    local prov = model_obj.provider
    prov:set_model(model_obj.name)
    local full_response = ""
    -- determine command params or fallback to {}
    local prov_cfg = self.providers[prov.name] or {}
    local cmd_params = (prov_cfg.params and prov_cfg.params.command) or {}
    self:query(
      nil,
      prov,
      utils.prepare_payload(conversation:get_messages(), model_obj.name, cmd_params),
      function(qid, chunk)
        if chunk then
          full_response = full_response .. chunk
        end
      end,
      vim.schedule_wrap(function(qid)
        local qt = self.queries:get(qid)
        local error_occurred = (not qt) or qt.error_occurred or false
        if self.options.enable_spinner and spinner then
          spinner:stop(error_occurred)
        end
        if error_occurred then
          vim.cmd("doautocmd User PrtDone")
          return
        end
        -- Clean the full response at the end
        local clean_response = full_response
          :gsub("```", "") -- Remove backticks
          :gsub("^:*", "") -- Remove leading colons
          :gsub(":*$", "") -- Remove trailing colons
          :gsub("\n", " ") -- Replace newlines with spaces
          :gsub("%s+", " ") -- Collapse multiple spaces
        -- Feed the cleaned response to the command line
        vim.api.nvim_feedkeys(":" .. clean_response, "n", true)
        vim.cmd("doautocmd User PrtDone")
      end)
    )
  end

  if params.args then
    local args = params.args or ""
    if args:match("%S") then
      callback(args)
      return
    end
  end

  local input_function = self.options.user_input_ui == "buffer" and ui.input
    or self.options.user_input_ui == "native" and vim.ui.input
  if input_function then
    input_function({ prompt = "🤖 Command ~ " }, function(input)
      if not input or input == "" or input:match("^%s*$") then
        return
      end
      callback(input)
    end)
  else
    logger.error("Invalid user input ui option: " .. self.options.user_input_ui)
  end
end

--- Stops all ongoing processes by killing associated jobs.
---@param options table|number|nil Options table or signal number for backwards compatibility
---   - options.signal: Signal to send to processes (default: 15)
---   - options.buffer: Buffer number to stop jobs for (nil = stop all)
---   - options.notify: Show notification after stopping (default: true)
function ChatHandler:stop(options)
  -- Backwards compatibility: if options is a number, treat it as signal
  if type(options) == "number" then
    options = { signal = options }
  end
  options = options or {}
  local signal = options.signal or 15
  local target_buf = options.buffer
  local show_notification = options.notify ~= false

  if self.pool:is_empty() then
    if show_notification then
      logger.warning("No active Parrot processes to stop")
    end
    return
  end

  local stopped_count = 0
  local cancelled_queries = {}

  -- Collect jobs to stop (either for specific buffer or all)
  for i = #self.pool._processes, 1, -1 do
    local process_info = self.pool._processes[i]
    local should_stop = target_buf == nil or process_info.buf == target_buf

    if should_stop then
      -- Mark associated query as cancelled
      if process_info.qid then
        self.queries:mark_cancelled(process_info.qid, "user")
        table.insert(cancelled_queries, process_info.qid)
      end

      -- Kill the job
      if not process_info.job:is_closing() then
        process_info.job:kill(signal)
        stopped_count = stopped_count + 1
      end

      -- Remove from pool
      table.remove(self.pool._processes, i)
    end
  end

  -- Clean up extmarks only (preserve generated text)
  vim.schedule(function()
    for _, qid in ipairs(cancelled_queries) do
      local qt = self.queries:get(qid)
      if qt then
        -- Clear namespace/extmarks only
        if qt.ns_id and qt.buf and vim.api.nvim_buf_is_valid(qt.buf) then
          pcall(vim.api.nvim_buf_clear_namespace, qt.buf, qt.ns_id, 0, -1)
        end
      end
    end

    -- Show notification
    if show_notification then
      if stopped_count > 0 then
        local msg = stopped_count == 1 and "Stopped 1 process" or string.format("Stopped %d processes", stopped_count)
        if target_buf then
          msg = msg .. " in current buffer"
        end
        logger.info(msg)
      else
        logger.warning("No active processes found" .. (target_buf and " in current buffer" or ""))
      end
    end

    -- Fire autocmd event for user hooks
    vim.cmd("doautocmd User PrtCancelled")
  end)
end

--- Context command
---@param params table Parameters for the context action.
function ChatHandler:context(params)
  self:toggle_close(self._toggle_kind.popup)
  -- if there is no selection, try to close context toggle
  if params.range ~= 2 then
    if self:toggle_close(self._toggle_kind.context) then
      return
    end
  end

  local cbuf = vim.api.nvim_get_current_buf()

  local git_root = futils.find_git_root()
  if git_root == "" then
    logger.warning("Not in a git repository")
    return
  end
  local file_name = utils.path_join(git_root, ".parrot.md")

  if vim.fn.filereadable(file_name) ~= 1 then
    vim.fn.writefile({ "Additional context is provided below.", "" }, file_name)
  end

  params.args = params.args or ""
  if params.args == "" then
    params.args = self.options.toggle_target
  end
  local target = chatutils.resolve_buf_target(params)
  local buf = self:open_buf(file_name, target, self._toggle_kind.context, true)

  if params.range == 2 then
    utils.append_selection(params, cbuf, buf, utils.trim(self.options.template_selection))
  end

  utils.feedkeys("G", "xn")
end

--- Opens a buffer
---@param file_name string Name of the file to open.
---@param target number Buffer target.
---@param kind number Kind of toggle.
---@param toggle boolean Whether to toggle the buffer.
---@return number Buffer number.
function ChatHandler:open_buf(file_name, target, kind, toggle)
  target = target or ui.BufTarget.current

  -- close previous popup if it exists
  self:toggle_close(self._toggle_kind.popup)

  if toggle then
    self:toggle_close(kind)
  end

  local close, buf, win

  if target == ui.BufTarget.popup then
    local old_buf = utils.get_buffer(file_name)

    buf, win, close, _ = ui.create_popup(
      old_buf,
      self._plugin_name .. " Popup",
      function(w, h)
        local top = self.options.style_popup_margin_top or 2
        local bottom = self.options.style_popup_margin_bottom or 8
        local left = self.options.style_popup_margin_left or 1
        local right = self.options.style_popup_margin_right or 1
        local max_width = self.options.style_popup_max_width or 160
        local ww = math.min(w - (left + right), max_width)
        local wh = h - (top + bottom)
        return ww, wh, top, (w - ww) / 2
      end,
      { on_leave = false, escape = false, persist = true, keep_buf = true },
      { border = self.options.style_popup_border or "single" }
    )

    if not toggle then
      self:toggle_add(self._toggle_kind.popup, { win = win, buf = buf, close = close })
    end

    local escaped = vim.fn.fnameescape(file_name)
    if old_buf == nil then
      -- read file into buffer and force write it
      vim.api.nvim_command("silent 0read " .. escaped)
      vim.api.nvim_command("silent file " .. escaped)
      vim.api.nvim_set_option_value("filetype", "markdown", { buf = buf })
    else
      -- move cursor to the beginning of the file and scroll to the end
      utils.feedkeys("ggG", "xn")
    end

    -- delete whitespace lines at the end of the file
    local last_content_line = utils.last_content_line(buf)
    vim.api.nvim_buf_set_lines(buf, last_content_line, -1, false, {})
    -- insert a new line at the end of the file
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "" })
    vim.api.nvim_command("silent write! " .. escaped)
  elseif target == ui.BufTarget.split then
    vim.api.nvim_command("split " .. vim.fn.fnameescape(file_name))
  elseif target == ui.BufTarget.vsplit then
    vim.api.nvim_command("vsplit " .. vim.fn.fnameescape(file_name))
  elseif target == ui.BufTarget.tabnew then
    vim.api.nvim_command("tabnew " .. vim.fn.fnameescape(file_name))
  else
    -- is it already open in a buffer?
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b) == file_name then
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(w) == b then
            vim.api.nvim_set_current_win(w)
            return b
          end
        end
      end
    end

    -- open in new buffer
    vim.api.nvim_command("edit " .. vim.fn.fnameescape(file_name))
  end

  buf = vim.api.nvim_get_current_buf()
  win = vim.api.nvim_get_current_win()
  close = close or function() end

  if not toggle then
    return buf
  end

  if target == ui.BufTarget.split or target == ui.BufTarget.vsplit then
    close = function()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
    end
  end

  if target == ui.BufTarget.tabnew then
    close = function()
      if vim.api.nvim_win_is_valid(win) then
        local tab = vim.api.nvim_win_get_tabpage(win)
        vim.api.nvim_set_current_tabpage(tab)
        vim.api.nvim_command("tabclose")
      end
    end
  end

  self:toggle_add(kind, { win = win, buf = buf, close = close })

  return buf
end

--- Creates a new chat file.
---@param params table Parameters for creating a new chat.
---@param toggle boolean Whether to toggle the chat buffer.
---@param chat_prompt string | nil Optional chat prompt.
---@return number # buffer number
function ChatHandler:_new_chat(params, toggle, chat_prompt)
  self:toggle_close(self._toggle_kind.popup)

  -- prepare filename
  local time = os.date("%Y-%m-%d.%H-%M-%S")
  local stamp = tostring(math.floor(vim.uv.hrtime() / 1000000) % 1000)
  local cbuf = vim.api.nvim_get_current_buf()
  -- make sure stamp is 3 digits
  while #stamp < 3 do
    stamp = "0" .. stamp
  end
  time = time .. "." .. stamp
  local filename = self.options.chat_dir .. "/" .. time .. ".md"

  if chat_prompt then
    local filetype = vim.filetype.match({ buf = cbuf }) or ""
    local fname = vim.api.nvim_buf_get_name(cbuf)
    local filecontent = table.concat(vim.api.nvim_buf_get_lines(cbuf, 0, -1, false), "\n")
    local multifilecontent = utils.get_all_buffer_content()
    local chat_placeholders = Placeholders:new(chat_prompt, "", "", filetype, fname, filecontent, multifilecontent)
    chat_prompt = chat_placeholders:return_render()
    chat_prompt = "- system: " .. utils.trim(chat_prompt):gsub("\n", " ") .. "\n"
  else
    chat_prompt = ""
  end

  local template = Placeholders:render_from_list(utils.trim(self.options.chat_template), {
    ["{{user}}"] = self.options.chat_user_prefix,
    ["{{optional}}"] = chat_prompt,
  })
  -- escape underscores (for markdown)
  template = template:gsub("_", "\\_")
  -- strip leading and trailing newlines
  template = template:gsub("^%s*(.-)%s*$", "%1") .. "\n"

  -- create chat file
  vim.fn.writefile(vim.split(template, "\n"), filename)
  self:bind_acp_chat(filename)
  local target = chatutils.resolve_buf_target(params)
  local buf = self:open_buf(filename, target, self._toggle_kind.chat, toggle)

  if params.range == 2 then
    utils.append_selection(params, cbuf, buf, utils.trim(self.options.template_selection))
  end
  utils.feedkeys("G", "xn")
  return buf
end

--- Creates a new chat.
---@param params table Parameters for creating a new chat.
---@param chat_prompt string Optional chat prompt.
---@return number # buffer number.
function ChatHandler:chat_new(params, chat_prompt)
  -- if chat toggle is open, close it and start a new one
  if self:toggle_close(self._toggle_kind.chat) then
    params.args = params.args or ""
    if params.args == "" then
      params.args = self.options.toggle_target
    end
    return self:_new_chat(params, true, chat_prompt)
  end

  if params.args == "" then
    params.args = self.options.toggle_target
  end
  return self:_new_chat(params, false, chat_prompt)
end

function ChatHandler:chat_toggle(params)
  self:toggle_close(self._toggle_kind.popup)
  if self:toggle_close(self._toggle_kind.chat) and params.range ~= 2 then
    return
  end

  -- create new chat file otherwise
  params.args = params.args or ""
  if params.args == "" then
    params.args = self.options.toggle_target
  end

  -- if the range is 2, we want to create a new chat file with the selection
  if params.range ~= 2 then
    local last_chat_file = self.state:get_last_chat()
    if last_chat_file and vim.fn.filereadable(last_chat_file) == 1 then
      self:open_buf(last_chat_file, chatutils.resolve_buf_target(params), self._toggle_kind.chat, true)
      return
    end
  end

  self:_new_chat(params, true)
end

--- Pastes selected text into the last chat.
---@param params table Parameters for pasting.
function ChatHandler:chat_paste(params)
  -- if there is no selection, do nothing
  if params.range ~= 2 then
    logger.warning("Please select some text to paste into the chat.")
    return
  end

  -- get current buffer
  local cbuf = vim.api.nvim_get_current_buf()

  local last_chat_file = self.state:get_last_chat()
  if not last_chat_file or vim.fn.filereadable(last_chat_file) ~= 1 then
    logger.info("No previous chat found; creating a new chat.")
    self:chat_new(params)
    return
  end

  params.args = params.args or ""
  if params.args == "" then
    params.args = self.options.toggle_target
  end
  local target = chatutils.resolve_buf_target(params)
  local buf = utils.get_buffer(last_chat_file)
  local win_found = false
  if buf then
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(w) == buf then
        vim.api.nvim_set_current_win(w)
        vim.api.nvim_set_current_buf(buf)
        win_found = true
        break
      end
    end
  end
  buf = win_found and buf or self:open_buf(last_chat_file, target, self._toggle_kind.chat, true)

  utils.append_selection(params, cbuf, buf, utils.trim(self.options.template_selection))
  utils.feedkeys("G", "xn")
end

function ChatHandler:chat_delete()
  -- get buffer and file
  local buf = vim.api.nvim_get_current_buf()
  local file_name = vim.api.nvim_buf_get_name(buf)

  -- trailing separator: a sibling like `chats_old` is not inside `chats`
  local chat_root = utils.resolve_path(self.options.chat_dir):gsub("/$", "") .. "/"
  if not utils.starts_with(utils.resolve_path(file_name), chat_root) then
    logger.warning("File is not in expected chat dir", { file_name = file_name })
    return
  end

  local clear_usage = function()
    self._chat_usage[utils.resolve_path(file_name)] = nil
    -- a running ACP turn would store its session again when it finishes
    self:stop({ buffer = buf, notify = false })
    for provider, session_id in pairs(self.state:forget_chat(file_name)) do
      require("parrot.acp.client").delete_stored_session(self.providers[provider] or {}, session_id)
    end
  end

  -- delete without confirmation
  if not self.options.chat_confirm_delete then
    futils.delete_file(file_name, self.options.chat_dir)
    clear_usage()
    return
  end

  -- ask for confirmation
  vim.ui.input({ prompt = "Delete " .. file_name .. "? [y/N] " }, function(input)
    if input and input:lower() == "y" then
      futils.delete_file(file_name, self.options.chat_dir)
      clear_usage()
    end
  end)
end

--- Handles chat responses
---@param params table Parameters for responding.
function ChatHandler:_chat_respond(params)
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()

  local model_obj = self:get_model("chat")
  local model_name = model_obj.name

  if not self.pool:unique_for_buffer(buf) then
    logger.warning("Another parrot process is already running for this buffer.")
    return
  end

  -- go to normal mode
  vim.cmd("stopinsert")

  -- get all lines
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  -- check if file looks like a chat file
  local file_name = vim.api.nvim_buf_get_name(buf)
  if not utils.is_chat(buf, file_name, self.options.chat_dir) then
    logger.warning("File does not look like a chat file", { file_name = file_name })
    return
  end

  local llm_prefix = self.options.llm_prefix
  local conversation, headers = Conversation.from_chat_buffer(lines, {
    user_prefix = self.options.chat_user_prefix,
    llm_prefix = llm_prefix,
    system_prompt = model_obj.system_prompt,
    line1 = params.range == 2 and params.line1 or nil,
    line2 = params.range == 2 and params.line2 or nil,
  })
  if not conversation then
    logger.error(headers)
    return
  end

  if headers.system and headers.system:match("%S") then
    ---@diagnostic disable-next-line: cast-local-type
    model_name = model_name .. " & custom system prompt"
  end

  local query_prov = model_obj.provider
  query_prov:set_model(model_obj.name)

  local llm_suffix =
    Placeholders:render_from_list("[{{llm}}]", { ["{{llm}}"] = model_name .. " - " .. query_prov.name })

  -- write assistant prompt
  local last_content_line = utils.last_content_line(buf)
  vim.api.nvim_buf_set_lines(buf, last_content_line, last_content_line, false, { "", llm_prefix .. llm_suffix, "" })

  local spinner = nil
  if self.options.enable_spinner then
    spinner = Spinner:new(self.options.spinner_type)
    spinner:start("calling API...", true) -- Enable progress tracking for chat
  end

  -- add completion context
  if self.has_completion then
    conversation:map_content(insert_contexts, "user")
  end

  -- determine chat params or fallback to {}
  local chat_cfg = self.providers[query_prov.name] or {}
  local chat_params = (chat_cfg.params and chat_cfg.params.chat) or {}
  local response_handler = ResponseHandler:new(
    self.queries,
    buf,
    win,
    utils.last_content_line(buf),
    true,
    "",
    not self.options.chat_free_cursor,
    spinner
  )
  self:query(
    buf,
    query_prov,
    utils.prepare_payload(conversation:get_messages(), model_obj.name, chat_params),
    response_handler:create_handler(),
    vim.schedule_wrap(function(qid)
      local qt = self.queries:get(qid)
      if self.options.enable_spinner and spinner then
        local error_occurred = (not qt) or qt.error_occurred or false
        spinner:stop(error_occurred)
      end
      -- the chat may have been deleted while the response was finishing
      if not qt or not vim.api.nvim_buf_is_valid(buf) then
        return
      end

      -- write user prompt
      last_content_line = utils.last_content_line(buf)
      utils.undojoin(buf)
      vim.api.nvim_buf_set_lines(
        buf,
        last_content_line,
        last_content_line,
        false,
        { "", "", self.options.chat_user_prefix, "" }
      )

      -- delete whitespace lines at the end of the file
      last_content_line = utils.last_content_line(buf)
      utils.undojoin(buf)
      vim.api.nvim_buf_set_lines(buf, last_content_line, -1, false, {})
      -- insert a new line at the end of the file
      utils.undojoin(buf)
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "" })

      -- if topic is "?" and provider has a topic config, then generate it (skip on error)
      if headers.topic == "?" and not qt.error_occurred then
        local topic_prov = model_obj.provider
        local cfg = self.providers[topic_prov.name] or {}
        if cfg.topic and cfg.topic.model then
          -- insert last model response and prepare new topic request
          conversation:add_message("assistant", qt.response)
          local topic_prompt = self.options.topic_prompt or cfg.topic_prompt or ""
          if topic_prompt == "" then
            logger.warning("No global or provider topic_prompt set for " .. topic_prov.name)
          end
          conversation:add_user_message(topic_prompt)

          -- prepare invisible buffer for the model to write to
          local topic_buf = vim.api.nvim_create_buf(false, true)
          local topic_resp_handler = ResponseHandler:new(self.queries, topic_buf, nil, 0, false, "", false)
          local topic_handler = topic_resp_handler:create_handler()
          topic_prov:set_model(cfg.topic.model)

          local topic_spinner = self.options.enable_spinner and Spinner:new(self.options.spinner_type) or nil
          if topic_spinner then
            topic_spinner:start("summarizing...", false) -- No progress tracking for short topic generation
          end
          local topic_payload =
            utils.prepare_payload(conversation:get_messages(), cfg.topic.model, cfg.topic.params or {})
          logger.debug("ChatHandler:query topic generation", {
            location = "ChatHandler:query",
            messages = conversation:get_messages(),
            topic_prov = topic_prov,
            payload = topic_payload,
          })
          self:query(
            nil,
            topic_prov,
            topic_payload,
            topic_handler,
            vim.schedule_wrap(function()
              if self.options.enable_spinner and topic_spinner then
                topic_spinner:stop()
              end
              -- get topic from invisible buffer
              local topic = vim.api.nvim_buf_get_lines(topic_buf, 0, -1, false)[1]
              -- close invisible buffer
              vim.api.nvim_buf_delete(topic_buf, { force = true })
              -- strip whitespace from ends of topic
              topic = topic:gsub("^%s*(.-)%s*$", "%1")
              -- strip dot from end of topic
              topic = topic:gsub("%.$", "")

              -- if topic is empty do not replace it
              if topic == "" then
                return
              end

              -- replace topic in current buffer
              utils.undojoin(buf)
              vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "# topic: " .. topic })
            end)
          )
        end
      end

      if not self.options.chat_free_cursor then
        local line = vim.api.nvim_buf_line_count(buf)
        utils.cursor_to_line(line, buf, win)
      end
      vim.cmd("doautocmd User PrtDone")
    end)
  )
end

--- Command to generate chat response
---@param params table Parameters for responding.
function ChatHandler:chat_respond(params)
  if params.args == "" then
    self:_chat_respond(params)
    return
  end

  -- ensure args is a single positive number
  local n_requests = tonumber(params.args)
  if n_requests == nil or math.floor(n_requests) ~= n_requests or n_requests <= 0 then
    logger.warning("args for ChatRespond should be a single positive number, not: " .. params.args)
    return
  end

  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)

  params.range = 2
  params.line1 = Conversation.nth_last_user_line(lines, n_requests, self.options.chat_user_prefix)
  params.line2 = #lines
  self:_chat_respond(params)
end

function ChatHandler:chat_finder()
  local has_fzf, fzf_lua = pcall(require, "fzf-lua")
  local has_telescope, telescope = pcall(require, "telescope")

  local filename_from_selection = function(selected)
    return string.match(selected[1], "(%d%d%d%d%-%d%d%-%d%d%.%d%d%-%d%d%-%d%d%.%d%d%d%.md)")
  end

  if has_fzf then
    -- copy: defaults.actions.files is shared by every fzf-lua files picker
    local actions = vim.tbl_extend("force", {}, require("fzf-lua").defaults.actions.files)
    actions["ctrl-p"] = function(selected)
      local filename = filename_from_selection(selected)
      return self:open_buf(self.options.chat_dir .. "/" .. filename, ui.BufTarget.popup, self._toggle_kind.chat, false)
    end
    -- add custom action to delete chat files
    actions["ctrl-d"] = {
      fn = function(selected, opts)
        local filename = filename_from_selection(selected)
        if vim.fn.confirm("Are you sure you want to delete " .. filename .. "?", "&Yes\n&No", 2) == 1 then
          futils.delete_file(self.options.chat_dir .. "/" .. filename, self.options.chat_dir)
          logger.info(filename .. " deleted")
          -- Return true to reload the picker after deletion
          return true
        end
        -- Return false if deletion was cancelled
        return false
      end,
      reload = true,
    }

    if self.options.toggle_target == "popup" then
      actions["default"] = actions["ctrl-p"]
    elseif self.options.toggle_target == "split" then
      actions["default"] = actions["ctrl-s"]
    elseif self.options.toggle_target == "vsplit" then
      actions["default"] = actions["ctrl-v"]
    elseif self.options.toggle_target == "tabnew" then
      actions["default"] = actions["ctrl-t"]
    end

    fzf_lua.fzf_exec('rg --no-heading "# topic:" --type=md --sortr=accessed', {
      cwd = self.options.chat_dir,
      prompt = "Chat selection ❯",
      fzf_opts = self.options.fzf_lua_opts,
      previewer = "builtin",
      actions = actions,
    })
    return
  elseif has_telescope then
    require("telescope.builtin").find_files({
      cwd = self.options.chat_dir,
    })
  else
    local chat_files = vim.tbl_filter(function(f)
      return f:match("%d+%.md$")
    end, vim.fn.glob(self.options.chat_dir .. "/*.md", true, true))
    vim.ui.select(chat_files, {
      prompt = "Select your chat file:",
      format_item = function(item)
        local read_first_line = function(it)
          local file = io.open(it, "r")
          if not file then
            logger.error("Failed to open file: " .. it)
            return ""
          end
          local first_line = file:read("*l")
          file:close()
          return first_line or ""
        end
        return read_first_line(item)
      end,
    }, function(selected_chat)
      if selected_chat == nil then
        logger.warning("Invalid chat file selection.")
        return
      end
      self:open_buf(
        selected_chat,
        chatutils.resolve_buf_target(self.options.toggle_target),
        self._toggle_kind.chat,
        false
      )
    end)
  end
end

--- Switches the current provider.
---@param selected_prov string Selected provider name.
---@param is_chat boolean True for chat provider, false for command provider.
function ChatHandler:switch_provider(selected_prov, is_chat)
  if selected_prov == nil then
    logger.warning("Empty provider selection")
    return
  end

  if self.providers[selected_prov] then
    self:set_provider(selected_prov, is_chat)
    logger.info("Switched to provider: " .. selected_prov)
    return
  else
    logger.error(
      string.format(
        "Provider '%s' not found. Available providers: %s",
        selected_prov,
        table.concat(self.available_providers, ", ")
      )
    )
    return
  end
end

--- Handles provider selection via fzf-lua, Telescope, or vim.ui.select
---@param params table Parameters for provider selection.
function ChatHandler:provider(params)
  local prov_arg = string.gsub(params.args, "^%s*(.-)%s*$", "%1")
  local buf = vim.api.nvim_get_current_buf()
  local file_name = vim.api.nvim_buf_get_name(buf)
  local is_chat = utils.is_chat(buf, file_name, self.options.chat_dir)

  if prov_arg ~= "" then
    self:switch_provider(prov_arg, is_chat)
    return
  end

  Picker.select(
    self.available_providers,
    { prompt = "Provider selection", fzf_opts = self.options.fzf_lua_opts },
    function(selected_prov)
      self:switch_provider(selected_prov, is_chat)
    end
  )
end

-- Switches the model for chat or command.
---@param is_chat boolean True for chat model, false for command model.
---@param selected_model string Selected model name.
---@param prov table Provider table.
function ChatHandler:switch_model(is_chat, selected_model, prov)
  if selected_model == nil then
    logger.warning("Empty model selection")
    return
  end
  if is_chat then
    self.state:set_model(prov.name, selected_model, "chat")
    logger.info("Chat model: " .. selected_model)
  else
    self.state:set_model(prov.name, selected_model, "command")
    logger.info("Command model: " .. selected_model)
  end
  self.state:refresh(self.available_providers, self.available_models)
  self:prepare_commands()
end

--- Handles model selection via fzf-lua or vim.ui.select
---@param params table Parameters for model selection.
function ChatHandler:model(params)
  local buf = vim.api.nvim_get_current_buf()
  local file_name = vim.api.nvim_buf_get_name(buf)
  local is_chat = utils.is_chat(buf, file_name, self.options.chat_dir)
  local prov = self:get_provider(is_chat)
  local model_name = string.gsub(params.args, "^%s*(.-)%s*$", "%1")

  if model_name ~= "" then
    self:switch_model(is_chat, model_name, prov)
    return
  end

  local function open_picker(models)
    Picker.select(models, { prompt = "Model selection", fzf_opts = self.options.fzf_lua_opts }, function(selected_model)
      self:switch_model(is_chat, selected_model, prov)
    end)
  end

  -- Get models with caching support; a cache miss fetches them asynchronously
  -- Note: model_cache_expiry_hours = 0 means "use cached models forever, don't fetch new"
  if prov:online_model_fetching() and self.options.model_cache_expiry_hours >= 0 then
    local spinner = self.options.enable_spinner and Spinner:new(self.options.spinner_type) or nil
    prov:get_available_models_cached(self.state, self.options.model_cache_expiry_hours, spinner, open_picker)
    return
  end
  open_picker(prov:get_available_models())
end

--- Template string for the last inline target (rewrite/append/prepend).
---@return string|nil
function ChatHandler:template_for_last_target()
  local key = ui.template_key_for_target(self.history.last_target)
  if not key then
    logger.error("Invalid last target", { last_target = self.history.last_target })
    return nil
  end
  return self.options[key]
end

-- Retries the last command action.
---@param params table Parameters for retrying.
--- Undoes the last inline edit only if it was actually applied and untouched since.
---@return boolean undone
function ChatHandler:undo_last_applied()
  local applied_buf = self.history.last_applied_buf
  local applied_tick = self.history.last_applied_tick
  if
    applied_buf
    and applied_tick
    and applied_buf == vim.api.nvim_get_current_buf()
    and vim.api.nvim_buf_is_valid(applied_buf)
    and vim.api.nvim_buf_get_changedtick(applied_buf) == applied_tick
  then
    vim.api.nvim_command("normal! u")
    self.history.last_applied_buf = nil
    self.history.last_applied_tick = nil
    return true
  end
  return false
end

function ChatHandler:retry(params)
  if self.history.last_line1 == nil and self.history.last_line2 == nil then
    return logger.error("No history available to retry", { history = self.history })
  end
  local template = self:template_for_last_target()
  if not template then
    return
  end
  self:undo_last_applied()
  logger.debug("ChatHandler:retry", { history = self.history })
  params.line1 = self.history.last_line1
  params.line2 = self.history.last_line2
  params.range = 2
  local model_obj = self:get_model("command")
  self:prompt(params, self.history.last_target, model_obj, nil, utils.trim(template), false)
end

-- Edit and rerun the last command action.
---@param params table Parameters for retrying.
function ChatHandler:edit(params)
  if self.history.last_line1 == nil and self.history.last_line2 == nil then
    return logger.error("No history available to retry", { history = self.history })
  end
  local template = self:template_for_last_target()
  if not template then
    return
  end
  self:undo_last_applied()
  logger.debug("ChatHandler:edit", { history = self.history })
  params.line1 = self.history.last_line1
  params.line2 = self.history.last_line2
  params.range = 2
  local model_obj = self:get_model("command")

  local input_function = self.options.user_input_ui == "buffer" and ui.input
    or self.options.user_input_ui == "native" and vim.ui.input
  if input_function then
    input_function({ prompt = "🤖 Edit ~ ", default = self.history.last_command }, function(input)
      if not input or input == "" or input:match("^%s*$") then
        return
      end
      self.history.last_command = input
      self:prompt(params, self.history.last_target, model_obj, nil, utils.trim(template), false)
    end)
  else
    logger.error("Invalid user input ui option: " .. self.options.user_input_ui)
  end
end

--- Prompts the user to send a model request.
---@param params table Parameters for prompting.
---@param target table | number Buffer target.
---@param model_obj table Model information.
---@param prompt string Optional prompt for user input.
---@param template string Template for generating the user prompt.
---@param reset_history boolean Whether to reset history.
function ChatHandler:prompt(params, target, model_obj, prompt, template, reset_history)
  -- enew, new, vnew, tabnew should be resolved into table
  if type(target) == "function" then
    target = target()
  end

  logger.debug("ChatHandler:prompt", { reset_history = reset_history })
  if reset_history == nil or reset_history then
    self.history = {
      last_selection = nil,
      last_command = nil,
      last_line1 = nil,
      last_line2 = nil,
    }
  end

  target = target or ui.Target.enew()

  -- get current buffer
  local buf = vim.api.nvim_get_current_buf()
  local src_buf = buf
  local win = vim.api.nvim_get_current_win()

  if not self.pool:unique_for_buffer(buf) then
    logger.warning("Another parrot process is already running for this buffer.")
    return
  end

  -- defaults to normal mode
  local selection = nil
  local prefix = ""
  local start_line = vim.api.nvim_win_get_cursor(0)[1]
  local end_line = start_line

  -- handle range
  if params.range == 2 then
    start_line = params.line1
    end_line = params.line2

    local details = utils.get_selection_details(buf, start_line, end_line)
    prefix = details.indent
    selection = details.text

    if selection == "" then
      logger.warning("Please select some text to rewrite")
      return
    end
    self.history.last_target = target
    self.history.last_line1 = start_line
    self.history.last_line2 = end_line
    self.history.last_selection = selection
  end

  self._selection_first_line = start_line
  self._selection_last_line = end_line

  local callback = function(command)
    if self.history.last_command then
      logger.debug("LAST COMMAND in use " .. self.history.last_command)
      command = self.history.last_command
    end
    -- dummy handler
    local handler = function() end
    -- default on_exit strips trailing backticks if response was markdown snippet
    local on_exit = function(qid)
      local qt = self.queries:get(qid)
      -- nothing was written, e.g. stopped before any output arrived
      if not qt or qt.first_line < 0 then
        return
      end
      -- if buf is not valid, return
      if not vim.api.nvim_buf_is_valid(buf) then
        return
      end

      local fl, ll = trim_response(buf, qt.first_line, qt.last_line)
      qt.first_line = fl
      qt.last_line = ll

      -- option to not select response automatically
      if not self.options.command_auto_select_response then
        vim.cmd("highlight clear PrtHandlerStandout")
        return
      end

      -- don't select popup response
      if target == ui.Target.popup then
        return
      end

      -- default works for rewrite and enew
      local start = fl
      local finish = ll

      if target == ui.Target.append then
        start = self._selection_first_line - 1
      end

      if target == ui.Target.prepend then
        finish = self._selection_last_line + ll - fl
      end

      -- select from first_line to last_line
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_set_cursor(win, { start + 1, 0 })
        vim.api.nvim_command("normal! V")
        vim.api.nvim_win_set_cursor(win, { finish + 1, 0 })
      end
    end

    -- prepare messages
    local conversation = Conversation:new()
    local filetype = vim.filetype.match({ buf = buf }) or ""
    local filename = vim.api.nvim_buf_get_name(buf)
    local prov = model_obj.provider
    self.history.last_command = command
    local sys_placeholders = Placeholders:new(model_obj.system_prompt, command, selection, filetype, filename, nil, nil)
    local sys_prompt = sys_placeholders:return_render()
    sys_prompt = sys_prompt or ""

    if sys_prompt ~= "" then
      local repo_instructions = futils.find_repo_instructions()
      if repo_instructions ~= "" and sys_prompt ~= "" then
        -- append the repository instructions from .parrot.md to the system prompt
        sys_prompt = sys_prompt .. "\n" .. repo_instructions
        logger.debug("ChatHandler:prompt - repo instructions appended", {
          repo_instructions = repo_instructions,
          sys_prompt = sys_prompt,
        })
      end
      conversation:add_system_message(sys_prompt)
    end

    local filecontent = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    local multifilecontent = utils.get_all_buffer_content()
    local user_placeholders =
      Placeholders:new(template, command, selection, filetype, filename, filecontent, multifilecontent)
    local user_prompt = user_placeholders:return_render()
    conversation:add_user_message(user_prompt)
    logger.debug("ChatHandler:prompt - `user_prompt`: " .. user_prompt)

    -- cancel possible visual mode before calling the model
    utils.feedkeys("<esc>", "xn")

    local cursor = true
    if not self.options.command_auto_select_response then
      cursor = false
    end

    -- Initialize spinner early for both preview and traditional handlers
    local spinner = nil
    if self.options.enable_spinner then
      spinner = Spinner:new(self.options.spinner_type)
      spinner:start("calling API...", true) -- Enable progress for interactive commands
    end

    -- mode specific logic
    local inline_mode = ui.inline_target_names[target]
    if inline_mode then
      if self.options.enable_preview_mode then
        local preview_handler = PreviewResponseHandler:new(
          self.queries,
          buf,
          win,
          inline_mode,
          start_line,
          end_line,
          prefix,
          self.options,
          spinner,
          self,
          params,
          model_obj,
          template
        )
        handler = preview_handler:create_handler()
        -- Custom on_exit to show preview
        on_exit = preview_handler:create_completion_handler()
      else
        -- Traditional immediate application: make room and write at insert_line
        local insert_line
        if inline_mode == "rewrite" then
          vim.api.nvim_buf_set_lines(buf, start_line - 1, end_line - 1, false, {})
          insert_line = start_line - 1
        elseif inline_mode == "append" then
          vim.api.nvim_win_set_cursor(0, { end_line, 0 })
          vim.api.nvim_put({ "" }, "l", true, true)
          insert_line = end_line
        else
          vim.api.nvim_win_set_cursor(0, { start_line, 0 })
          vim.api.nvim_put({ "" }, "l", false, true)
          insert_line = start_line - 1
        end
        handler = ResponseHandler
          :new(self.queries, buf, win, insert_line, true, prefix, cursor and not self.options.chat_free_cursor)
          :create_handler()
        on_exit = function(qid)
          local qt = self.queries:get(qid)
          if qt and not qt.error_occurred and not qt.cancelled and vim.api.nvim_buf_is_valid(buf) then
            self.history.last_applied_buf = buf
            self.history.last_applied_tick = vim.api.nvim_buf_get_changedtick(buf)
          end
        end
      end
    elseif target == ui.Target.popup then
      self:toggle_close(self._toggle_kind.popup)
      -- create a new buffer
      local popup_close = nil
      buf, win, popup_close, _ = ui.create_popup(
        nil,
        self._plugin_name .. " popup (close with <esc>/<C-c>)",
        function(w, h)
          local top = self.options.style_popup_margin_top or 2
          local bottom = self.options.style_popup_margin_bottom or 8
          local left = self.options.style_popup_margin_left or 1
          local right = self.options.style_popup_margin_right or 1
          local max_width = self.options.style_popup_max_width or 160
          local ww = math.min(w - (left + right), max_width)
          local wh = h - (top + bottom)
          return ww, wh, top, (w - ww) / 2
        end,
        { on_leave = true, escape = true },
        { border = self.options.style_popup_border or "single" }
      )
      -- set the created buffer as the current buffer
      vim.api.nvim_set_current_buf(buf)
      -- set the filetype to markdown
      vim.api.nvim_set_option_value("filetype", "markdown", { buf = buf })
      -- better text wrapping
      vim.api.nvim_command("setlocal wrap linebreak")
      -- prepare handler
      handler = ResponseHandler:new(self.queries, buf, win, 0, false, "", false, spinner):create_handler()
      self:toggle_add(self._toggle_kind.popup, { win = win, buf = buf, close = popup_close })
    elseif type(target) == "table" then
      if target.type == ui.Target.new().type then
        vim.cmd("split")
        win = vim.api.nvim_get_current_win()
      elseif target.type == ui.Target.vnew().type then
        vim.cmd("vsplit")
        win = vim.api.nvim_get_current_win()
      elseif target.type == ui.Target.tabnew().type then
        vim.cmd("tabnew")
        win = vim.api.nvim_get_current_win()
      end

      buf = vim.api.nvim_create_buf(true, true)
      vim.api.nvim_set_current_buf(buf)

      local group = utils.create_augroup("PrtScratchSave" .. utils.uuid(), { clear = true })
      vim.api.nvim_create_autocmd({ "BufWritePre" }, {
        buffer = buf,
        group = group,
        callback = function(ctx)
          vim.api.nvim_set_option_value("buftype", "", { buf = ctx.buf })
          vim.api.nvim_buf_set_name(ctx.buf, ctx.file)
          vim.api.nvim_command("w!")
          vim.api.nvim_del_augroup_by_id(ctx.group)
        end,
      })

      vim.api.nvim_set_option_value("filetype", "markdown", { buf = buf })

      handler = ResponseHandler
        :new(self.queries, buf, win, 0, false, "", cursor and not self.options.chat_free_cursor, spinner)
        :create_handler()
    end

    -- call the model and write the response
    prov:set_model(model_obj.name)

    -- add completion context
    if self.has_completion then
      conversation:map_content(insert_contexts, "user")
    end

    -- determine command params or fallback to {}
    local prov_cfg = self.providers[prov.name] or {}
    local cmd_params = (prov_cfg.params and prov_cfg.params.command) or {}
    local payload = utils.prepare_payload(conversation:get_messages(), model_obj.name, cmd_params)
    if prov.type == "acp" then
      payload.acp_cwd_buf = src_buf -- the agent works in the edited file's repo (`buf` may be a popup now)
    end
    self:query(
      src_buf,
      prov,
      payload,
      handler,
      vim.schedule_wrap(function(qid)
        local qt = self.queries:get(qid)
        if self.options.enable_spinner and spinner then
          local error_occurred = (not qt) or qt.error_occurred or false
          spinner:stop(error_occurred)
        end
        -- Call the custom on_exit handler if it exists
        if on_exit then
          on_exit(qid)
        end
        vim.cmd("doautocmd User PrtDone")
      end)
    )
  end

  vim.schedule(function()
    if params.args and self.options.prompts[params.args] then
      local predefined_prompt = self.options.prompts[params.args]
      logger.debug("ChatHandler: predefined_prompt" .. predefined_prompt)
      callback(predefined_prompt)
      return
    else
      local args = params.args or ""
      if args:match("%S") then
        callback(args)
        return
      end
    end

    -- if prompt is not provided, run the command directly
    if not prompt or prompt == "" then
      callback(nil)
      return
    end

    local input_function = self.options.user_input_ui == "buffer" and ui.input
      or self.options.user_input_ui == "native" and vim.ui.input
    if input_function then
      input_function({ prompt = prompt }, function(input)
        if not input or input == "" or input:match("^%s*$") then
          return
        end
        callback(input)
      end)
    else
      logger.error("Invalid user input ui option: " .. self.options.user_input_ui)
    end
  end)
end

--- Registers a new query and drops old ones that are no longer running.
---@return string # the query id
function ChatHandler:add_query(buf, provider, payload, handler, on_exit)
  local qid = utils.uuid()
  self.queries:add(qid, {
    timestamp = os.time(),
    buf = buf,
    provider = provider.name,
    payload = payload,
    handler = handler,
    on_exit = on_exit,
    response = "",
    first_line = -1,
    last_line = -1,
    ns_id = nil,
    ex_id = nil,
    error_occurred = false,
    usage = {},
  })
  self.queries:cleanup(8, 60, function(id)
    return self.pool:has_qid(id)
  end)
  return qid
end

function ChatHandler:acp_query(buf, provider, payload, handler, on_exit)
  if not provider:verify() then
    if on_exit then
      on_exit(nil)
    end
    return
  end

  local qid = self:add_query(buf, provider, payload, handler, on_exit)
  provider:set_model(payload.model)

  local acp_sessions = require("parrot.acp.sessions")
  -- payload.acp_scope_buf: slash commands write into a popup but target the chat's session
  local scope = acp_sessions.session_scope(payload.acp_scope_buf or buf, self.options.chat_dir, self.state)
  if scope.kind == "command" and payload.acp_cwd_buf then
    scope.cwd = acp_sessions.buffer_cwd(payload.acp_cwd_buf)
  end
  -- stands in for a curl process in the pool, so stopping it cancels the prompt
  local fake_job = {
    pid = qid,
    is_closing = function()
      return false
    end,
    kill = function()
      require("parrot.acp.client").cancel(qid)
    end,
  }

  self.pool:add(fake_job, buf, qid, scope.kind)

  provider:prompt({
    qid = qid,
    state = self.state,
    messages = payload.messages,
    raw = payload.acp_raw,
    session_kind = scope.kind,
    session_key = scope.key,
    cwd = scope.cwd,
    on_chunk = function(chunk)
      local qt = self.queries:get(qid)
      if not qt or qt.cancelled then
        return
      end
      if type(chunk) == "string" and #chunk > 0 then
        qt.response = qt.response .. chunk
        handler(qid, chunk)
      end
    end,
    on_error = function(err)
      logger.error("ACP prompt error: " .. tostring(err))
      local qt = self.queries:get(qid)
      if qt then
        qt.error_occurred = true
      end
    end,
    on_done = function(result)
      local qt = self.queries:get(qid)
      local meta = result and result._meta
      if qt and meta and (meta.totalTokens or 0) > 0 then
        qt.usage = {
          prompt_tokens = meta.inputTokens,
          completion_tokens = meta.outputTokens,
          total_tokens = meta.totalTokens,
        }
        self:report_usage(qid, buf)
      end
      if on_exit then
        on_exit(qid)
      end
      self.pool:remove(fake_job.pid)
    end,
  })
end

--- Running token totals of a chat file, accumulated over its requests.
---@param file_name string Path of the chat file.
---@return table # { requests = number, tokens = number, context = number }
function ChatHandler:get_chat_usage(file_name)
  local key = utils.resolve_path(file_name)
  local acc = self._chat_usage[key]
  if not acc then
    acc = { requests = 0, tokens = 0, context = 0 }
    self._chat_usage[key] = acc
  end
  return acc
end

--- Sums token fields from a finished query into per-chat totals when applicable.
--- A chat re-sends its whole history every turn, so prompt tokens are not summed:
--- `context` is the latest prompt size, `tokens` the cumulative billed total.
---@param qid string Query id.
---@param buf number|nil Buffer the query wrote into.
---@return table|nil usage, number|nil total, table|nil chat_total
function ChatHandler:accumulate_usage(qid, buf)
  local qt = self.queries:get(qid)
  local usage = qt and qt.usage
  if not usage or next(usage) == nil then
    return nil
  end

  local total = usage.total_tokens
  if not total and usage.prompt_tokens and usage.completion_tokens then
    total = usage.prompt_tokens + usage.completion_tokens
  end

  local chat_total = nil
  local file_name = buf and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf)
  if file_name and utils.is_chat(buf, file_name, self.options.chat_dir) then
    local acc = self:get_chat_usage(file_name)
    acc.requests = acc.requests + 1
    acc.tokens = acc.tokens + (total or 0)
    acc.context = usage.prompt_tokens or acc.context
    chat_total = acc
  end

  return usage, total, chat_total
end

--- Accumulates usage, then notifies when `report_usage` is enabled.
---@param qid string Query id.
---@param buf number|nil Buffer the query wrote into.
function ChatHandler:report_usage(qid, buf)
  local usage, total, chat_total = self:accumulate_usage(qid, buf)
  if not usage or not self.options.report_usage then
    return
  end

  local msg = string.format(
    "Token usage: %s prompt, %s completion, %s total",
    usage.prompt_tokens or "?",
    usage.completion_tokens or "?",
    total or "?"
  )
  if chat_total then
    msg = msg .. string.format(" | chat: %d requests, %d tokens", chat_total.requests, chat_total.tokens)
  end
  logger.info(msg)
end

function ChatHandler:query(buf, provider, payload, handler, on_exit)
  -- make sure handler is a function
  if type(handler) ~= "function" then
    logger.error("Unexpected handler function", {
      method = "ChatHandler:query",
      type = type(handler),
      handler = handler,
    })
    if on_exit then
      on_exit(nil)
    end
    return
  end

  if provider.type == "acp" then
    return self:acp_query(buf, provider, payload, handler, on_exit)
  end

  if not provider:verify() then
    logger.error("Provider verification failed", {
      method = "ChatHandler:query",
      provider = provider.name,
    })
    if on_exit then
      on_exit(nil)
    end
    return
  end

  local qid = self:add_query(buf, provider, payload, handler, on_exit)

  -- Merge the token counts a chunk reports; APIs may send them in several pieces.
  local collect_usage = function(raw)
    local qt = self.queries:get(qid)
    if not qt or not provider.extract_usage then
      return
    end
    local usage = provider:extract_usage(raw)
    if not usage then
      return
    end
    for key, value in pairs(usage) do
      qt.usage[key] = value
    end
  end

  local curl_params = vim.deepcopy(self.options.curl_params or {})
  payload = provider:preprocess_payload(payload)
  local args = {
    "--no-buffer",
    "--silent",
    "--fail-with-body",
    "-d",
    "@-",
  }

  for _, parg in ipairs(provider:curl_params()) do
    table.insert(curl_params, parg)
  end

  for _, arg in ipairs(args) do
    table.insert(curl_params, arg)
  end

  local json_payload = vim.json.encode(payload)
  logger.debug("ChatHandler:query json payload", {
    json_payload = json_payload,
  })

  -- vim.system delivers raw chunks, so collect the full output and split it into lines ourselves
  local stdout_chunks = {}
  local pending = ""
  local safe_curl_params, cleanup_curl_cfg = utils.prepare_curl_args(curl_params)
  local job
  local spawn_ok, spawned = pcall(vim.system, { "curl", unpack(safe_curl_params) }, {
    stdin = json_payload,
    stdout = function(_, data)
      logger.debug("ChatHandler:query on_stdout", {
        data = data,
      })
      data = data and data:gsub("\r", "") -- strip carriage returns of CRLF streams
      table.insert(stdout_chunks, data or "")
      -- keep the trailing partial line until the next chunk; flush it at EOF (data == nil)
      local lines = vim.split(pending .. (data or ""), "\n")
      pending = data and table.remove(lines) or ""
      local qt = self.queries:get(qid)
      if not qt then
        return
      end

      -- an error here would keep vim.system from closing the pipe, so on_exit would never run
      local ok, err = pcall(function()
        for _, line in ipairs(lines) do
          local raw_json = string.gsub(line, "^data:", "")
          collect_usage(raw_json)
          local content = provider:process_stdout(raw_json)
          if type(content) == "string" and #content > 0 then
            qt.response = qt.response .. content
            handler(qid, content)
          end
        end
      end)
      if not ok then
        qt.error_occurred = true
        logger.error("ChatHandler:query failed to process output: " .. tostring(err))
      end
    end,
  }, function(res)
    cleanup_curl_cfg()
    -- the process is gone; drop it before any early return below
    self.pool:remove(job.pid)
    local result = table.concat(stdout_chunks)
    logger.debug("ChatHandler:query on_exit", {
      response = result,
    })
    if res.code ~= 0 then
      pcall(function()
        provider:process_onexit(result)
      end)
      logger.error("ChatHandler:query curl failed", {
        exit_code = res.code,
        response = result,
        stderr = res.stderr,
      })
      -- Mark query as having an error
      local qt = self.queries:get(qid)
      if qt then
        qt.error_occurred = true
      end
      if on_exit then
        on_exit(qid)
      end
      return
    end

    collect_usage(result)
    -- on_exit runs in a fast event; report_usage touches the buffer API
    vim.schedule(function()
      self:report_usage(qid, buf)
    end)

    local exit_content = provider:process_onexit(result)
    if exit_content then
      local qt = self.queries:get(qid)
      if not qt then
        return
      end
      qt.response = qt.response .. exit_content
      handler(qid, exit_content)
    end

    if on_exit then
      on_exit(qid)
    end
    local qt = self.queries:get(qid)
    if qt and qt.ns_id and qt.buf then
      vim.schedule(function()
        pcall(vim.api.nvim_buf_clear_namespace, qt.buf, qt.ns_id, 0, -1)
      end)
    end
  end)
  if not spawn_ok then
    cleanup_curl_cfg()
    logger.error("ChatHandler:query failed to spawn curl: " .. tostring(spawned))
    local qt = self.queries:get(qid)
    if qt then
      qt.error_occurred = true
    end
    if on_exit then
      on_exit(qid)
    end
    return
  end
  job = spawned

  -- Determine target type for better tracking
  local target_type = "unknown"
  if buf and vim.api.nvim_buf_is_valid(buf) then
    local file_name = vim.api.nvim_buf_get_name(buf)
    local utils_module = require("parrot.utils")
    if utils_module.is_chat(buf, file_name, self.options.chat_dir) then
      target_type = "chat"
    end
  end

  self.pool:add(job, buf, qid, target_type)
  logger.debug("ChatHandler:query pool updated", {
    pool = self.pool,
    qid = qid,
  })
end

return ChatHandler
