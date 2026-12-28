local ChatHandler = require("parrot.chat_handler")
local init_provider = require("parrot.provider").init_provider
local utils = require("parrot.utils")
local State = require("parrot.state")

local M = {
  ui = require("parrot.ui"),
  logger = require("parrot.logger"),
}
local system_chat_prompt = [[
You are a versatile AI assistant with capabilities
extending to general knowledge and coding support. When engaging
with users, please adhere to the following guidelines to ensure
the highest quality of interaction:

- Admit when unsure by saying 'I don't know.'
- Ask for clarification when needed.
- Use first principles thinking to analyze queries.
- Start with the big picture, then focus on details.
- Apply the Socratic method to enhance understanding.
- Include all necessary code in your responses.
- Stay calm and confident with each task.
]]

local system_command_prompt = [[
You are an AI specializing in software development
tasks, including code editing, completion, and debugging. Your
responses should strictly pertain to the code provided. Please ensure
that your reply is solely focused on the code snippet in question.
]]

local defaults = {
  providers = {},
  cmd_prefix = "Prt",
  curl_params = {},
  system_prompt = {
    chat = system_chat_prompt,
    command = system_command_prompt,
  },
  state_dir = vim.fn.stdpath("data") .. "/parrot/persisted",
  chat_dir = vim.fn.stdpath("data") .. "/parrot/chats",
  chat_user_prefix = "🗨:",
  llm_prefix = "🦜:",
  chat_confirm_delete = true,
  chat_shortcut_respond = { modes = { "n", "i", "v", "x" }, shortcut = "<C-g><C-g>" },
  chat_shortcut_delete = { modes = { "n", "i", "v", "x" }, shortcut = "<C-g>d" },
  chat_shortcut_stop = { modes = { "n", "i", "v", "x" }, shortcut = "<C-g>s" },
  chat_shortcut_new = { modes = { "n", "i", "v", "x" }, shortcut = "<C-g>c" },
  chat_free_cursor = false,
  toggle_target = "vsplit",
  user_input_ui = "native",
  style_popup_border = "single",
  style_popup_margin_bottom = 8,
  style_popup_margin_left = 1,
  style_popup_margin_right = 2,
  style_popup_margin_top = 2,
  style_popup_max_width = 160,
  command_prompt_prefix_template = "🤖 {{llm}} ~ ",
  command_auto_select_response = true,
  model_cache_expiry_hours = 48,
  -- Notify about the token usage of each request, when the provider reports it.
  -- OpenAI-compatible APIs only send usage while streaming if the request asks for
  -- it, so also set `params.chat.stream_options = { include_usage = true }` there.
  report_usage = false,
  fzf_lua_opts = {
    ["--ansi"] = true,
    ["--sort"] = "",
    ["--info"] = "inline",
    ["--layout"] = "reverse",
    ["--preview-window"] = "nohidden:right:75%",
  },
  enable_spinner = true,
  spinner_type = "dots",
  show_context_hints = false,
  enable_preview_mode = true,
  preview_auto_apply = false, -- If true, applies changes automatically after preview timeout
  preview_timeout = 10000, -- Time in ms before auto-apply (if enabled)
  preview_border = "rounded",
  preview_max_width = 120,
  preview_max_height = 30,
  chat_template = [[
  # topic: ?
  {{optional}}
  ---

  {{user}}]],

  topic_prompt = [[
  Summarize the topic of our conversation above
  in three or four words. Respond only with those words.
  ]],
  template_selection = [[
  I have the following content from {{filename}}:

  ```{{filetype}}
  {{selection}}
  ```

  {{command}}
  ]],
  template_rewrite = [[
  I have the following content from {{filename}}:

  ```{{filetype}}
  {{selection}}
  ```

  {{command}}
  Respond exclusively with the snippet that should replace the selection above.
  DO NOT RESPOND WITH ANY TYPE OF COMMENTS, JUST THE CODE!!!
  ]],
  template_append = [[
  I have the following content from {{filename}}:

  ```{{filetype}}
  {{selection}}
  ```

  {{command}}
  Respond exclusively with the snippet that should be appended after the selection above.
  DO NOT RESPOND WITH ANY TYPE OF COMMENTS, JUST THE CODE!!!
  DO NOT REPEAT ANY CODE FROM ABOVE!!!
  ]],
  template_prepend = [[
  I have the following content from {{filename}}:

  ```{{filetype}}
  {{selection}}
  ```

  {{command}}
  Respond exclusively with the snippet that should be prepended before the selection above.
  DO NOT RESPOND WITH ANY TYPE OF COMMENTS, JUST THE CODE!!!
  DO NOT REPEAT ANY CODE FROM ABOVE!!!
  ]],
  template_command = "{{command}}",
  template_nvim_cmd = [[
  You are a Neovim command generator.
  Given a plain‐English request, reply with ONLY the exact command, nothing else.
  Do NOT include any backticks, colons, or other formatting.
  Do NOT include any explanations, just the plain Vim command.

  The command should be valid and executable in Vim.
  For example, if the request is "exit vim", respond with just "q".
  Other examples:
  - Request: Save file and quit editor. Command: wq
  - Request: Yank the next 5 lines. Command: 5yy
  - Request: Replace every occurrence of foo with bar. Command: %s/foo/bar/g
  - Request: Open the file init.lua. Command: :e init.lua
  - Request: Delete current line and next 3 lines. Command: normal d3j
  - Request: Sort lines 1 through 20. Command: 1,20sort
  - Request: Delete all lines containing DEBUG. Command: g/DEBUG/d
  - Request: Search for lines starting with "This". Command: /^This
  - Request: Split current window vertically. Command: vsplit
  - Request: Search for function test. Command: /function test

  Here is the request:
  {{command}}
  ]],

  hooks = {
    Info = function(plugin, params)
      local bufnr = vim.api.nvim_create_buf(false, true)
      local copy = utils.redact_sensitive(plugin)
      local plugin_info = string.format("Plugin structure:\n%s", vim.inspect(copy))
      local params_info = string.format("Command params:\n%s", vim.inspect(params))
      local lines = vim.split(plugin_info .. "\n" .. params_info, "\n")
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      vim.api.nvim_win_set_buf(0, bufnr)
    end,
    Log = function(parrot, _)
      vim.cmd("edit " .. vim.fn.fnameescape(parrot.logger._logfile))
    end,
    Status = function(parrot, _)
      local status_info = parrot.get_status_info()
      local provider = status_info.is_chat and status_info.prov.chat or status_info.prov.command
      local status = string.format("%s (%s)", provider.name, status_info.model)
      local usage = status_info.usage
      if usage and usage.requests > 0 then
        status = status
          .. string.format(
            " | chat: %d requests, %d tokens, %d in context",
            usage.requests,
            usage.tokens,
            usage.context
          )
      end
      parrot.logger.info(string.format("Current provider: %s", status))
    end,
    -- PrtImplement rewrites the provided selection/range based on comments in it
    Implement = function(parrot, params)
      local template = [[
      Consider the following content from {{filename}}:

      ```{{filetype}}
      {{selection}}
      ```

      Please rewrite this according to the contained instructions.
      Respond exclusively with the snippet that should replace the selection above.
      ]]
      local model_obj = parrot.get_model("command")
      parrot.logger.info("Implementing selection with model: " .. model_obj.name)
      parrot.Prompt(params, parrot.ui.Target.rewrite, model_obj, nil, template)
    end,
    -- PrtAsk simply provides an answer to a question within a popup window
    Ask = function(parrot, params)
      local template = [[
      In light of your existing knowledge base, please generate a response that
      is succinct and directly addresses the question posed. Prioritize accuracy
      and relevance in your answer, drawing upon the most recent information
      available to you. Aim to deliver your response in a concise manner,
      focusing on the essence of the inquiry.
      Question: {{command}}
      ]]
      local model_obj = parrot.get_model("command")
      parrot.logger.info("Asking model: " .. model_obj.name)
      parrot.Prompt(params, parrot.ui.Target.popup, model_obj, "🤖 Ask ~ ", template)
    end,
    -- PrtAcpSlashCommand — grok slash commands (/compact, /context, …)
    AcpSlashCommand = function(parrot, params)
      require("parrot.acp.ui").select_slash_command(parrot, params)
    end,
    -- PrtAcpMode — grok permission toggles (always-approve on/off)
    AcpMode = function(parrot, params)
      require("parrot.acp.ui").select_mode(parrot, params)
    end,
    -- PrtReloadCache reloads cached models for all or specific providers
    ReloadCache = function(parrot, params)
      local provider = params.args ~= "" and params.args or nil -- Optional provider name from command args
      local state = parrot.chat_handler.state
      local spinner = parrot.options.enable_spinner and require("parrot.spinner"):new(parrot.options.spinner_type)
        or nil

      -- Validate provider if specified
      if provider and not vim.tbl_contains(parrot.available_providers, provider) then
        parrot.logger.error("Provider '" .. provider .. "' is not configured or available")
        return
      end

      -- Clear cache
      state:clear_cache(provider)

      -- Determine providers to reload (only available ones)
      local providers_to_reload = provider and { provider } or parrot.available_providers

      -- Refetch models (similar to setup logic, only for available providers)
      for _, prov_name in ipairs(providers_to_reload) do
        local _prov = require("parrot.provider").init_provider(
          vim.tbl_deep_extend("force", { name = prov_name }, parrot.providers[prov_name])
        )
        if _prov:online_model_fetching() and parrot.options.model_cache_expiry_hours >= 0 then
          local endpoint_hash = require("parrot.utils").generate_endpoint_hash(_prov)
          parrot.logger.info("Reloading model cache for " .. prov_name)
          local fresh_models =
            _prov:get_available_models_cached(state, parrot.options.model_cache_expiry_hours, spinner)
          parrot.available_models[prov_name] = fresh_models
        end
      end

      -- Refresh state with updated models
      state:refresh(parrot.available_providers, parrot.available_models)
      parrot.logger.info("Model cache reloaded" .. (provider and " for " .. provider or " for all providers"))
    end,
  },
  prompts = {
    ["ProofReader"] = "You are a professional proofreader looking for spell and grammar errors",
    ["CodeFixer"] = [[
    You are a proficient programmer in the provided language. I want you to
    look for errors and bugs within the provided snippet. Simply assume that you
    have access to the used libraries and packages, hence skip importing them.
    ]],
    ["CodeFixerContext"] = [[
    You are a proficient programmer in the provided language. I want you to
    look for errors and bugs within the provided snippet given the full file content

    ```{{filetype}}
    {{filecontent}}
    ```
    ]],
  },
}

M.get_prompt_keys = function(options)
  local keys = {}
  for k, v in pairs(options.prompts) do
    if v and v ~= "" then
      table.insert(keys, k)
    end
  end
  return keys
end

M.merge_providers = function(default_providers, user_providers)
  local result = {}
  for provider, config in pairs(user_providers) do
    result[provider] = vim.tbl_deep_extend("force", default_providers[provider] or {}, config)
  end
  return result
end

M.loaded = false
M.options = nil
M.providers = nil
M.hooks = nil

function M.setup(opts)
  if vim.fn.has("nvim-0.11") == 0 then
    return M.logger.notify("parrot.nvim requires Neovim >= 0.11", vim.log.levels.ERROR)
  end

  math.randomseed(os.time())

  opts = opts or {}
  M.options = vim.tbl_deep_extend("force", {}, defaults, opts)
  M.providers = type(opts.providers) == "table" and opts.providers or {}
  -- Ensure each provider has params for chat and command, defaulting to OpenAI-style params or empty
  -- local default_params = (defaults.providers.openai and defaults.providers.openai.params) or { chat = {}, command = {} }
  -- for _, prov in pairs(M.providers) do
  --   prov.params = vim.tbl_deep_extend("force", {}, default_params, prov.params or {})
  -- end
  M.options.providers = nil
  M.hooks = M.options.hooks
  M.options.hooks = nil

  -- resolve symlinks
  local chat_dir_stat = vim.uv.fs_lstat(M.options.chat_dir)
  if chat_dir_stat and chat_dir_stat.type == "link" then
    M.options.chat_dir = vim.fn.resolve(M.options.chat_dir)
  end
  local state_dir_stat = vim.uv.fs_lstat(M.options.state_dir)
  if state_dir_stat and state_dir_stat.type == "link" then
    M.options.state_dir = vim.fn.resolve(M.options.state_dir)
  end

  -- Create directories for all config entries ending with "_dir"
  for k, v in pairs(M.options) do
    if type(v) == "string" and k:match("_dir$") then
      local dir = v:gsub("/$", "")
      M.options[k] = dir
      vim.fn.mkdir(dir, "p")
    end
  end

  -- Initialize state early to enable caching
  local temp_state = State:new(M.options.state_dir)

  local valid_providers = {}
  local available_models = {}
  local stale_providers = {}

  -- Check each provider individually; skip misconfigured providers instead of aborting setup
  for _, prov_name in ipairs(vim.tbl_keys(M.providers)) do
    local raw_cfg = M.providers[prov_name]
    if type(raw_cfg) ~= "table" then
      M.logger.warning("Skipping provider '" .. tostring(prov_name) .. "': configuration must be a table")
    else
      local provider_config = vim.tbl_deep_extend("force", {
        name = prov_name,
      }, raw_cfg)
      local ok, _prov = pcall(init_provider, provider_config)
      if not ok or not _prov then
        M.logger.warning("Skipping provider '" .. prov_name .. "' due to configuration error: " .. tostring(_prov))
      else
        table.insert(valid_providers, prov_name)

        -- Use cached model fetching if provider has model_endpoint
        -- Note: model_cache_expiry_hours = 0 means "use cached models forever, don't fetch new"
        if _prov:online_model_fetching() and M.options.model_cache_expiry_hours >= 0 then
          -- Check cache validity for this specific provider
          local endpoint_hash = utils.generate_endpoint_hash(_prov)
          if not temp_state:is_cache_valid(prov_name, M.options.model_cache_expiry_hours, endpoint_hash) then
            table.insert(stale_providers, _prov)
          end

          -- until then, a stale cache of the same endpoint beats the static models (a saved model stays valid)
          local cache = vim.tbl_get(temp_state.file_state, prov_name, "cached_models") or {}
          local cached = cache.endpoint_hash == endpoint_hash and cache.models or {}
          available_models[prov_name] = #cached > 0 and cached or _prov.models
        else
          -- Fall back to static models for providers without model_endpoint
          available_models[prov_name] = _prov.models
        end
      end
    end
  end

  M.available_providers = valid_providers

  -- Clean up cache for removed providers
  temp_state:cleanup_cache(M.available_providers)

  -- Now refresh the state with all available models
  temp_state:refresh(M.available_providers, available_models)

  M.available_models = available_models

  table.sort(M.available_providers)
  M.register_hooks(M.hooks, M.options)

  M.cmd = {
    ChatFinder = "chat_finder",
    Stop = "stop",
    ChatNew = "chat_new",
    ChatToggle = "chat_toggle",
    ChatPaste = "chat_paste",
    ChatDelete = "chat_delete",
    ChatRespond = "chat_respond",
    Context = "context",
    Model = "model",
    Provider = "provider",
    Retry = "retry",
    Edit = "edit",
    Rewrite = "Rewrite",
    Append = "Append",
    Prepend = "Prepend",
    Cmd = "Cmd",
  }

  M.chat_handler = ChatHandler:new(M.options, M.providers, M.available_providers, M.available_models, M.cmd)
  M.chat_handler:prepare_commands()
  M.add_default_commands(M.cmd, M.hooks, M.options)
  M.chat_handler:buf_handler()

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("ParrotAcpCleanup", { clear = true }),
    callback = function()
      require("parrot.acp.client").terminate_all()
    end,
  })

  M.loaded = true

  -- Fetch the models of stale caches without blocking the startup (`grok models` takes seconds)
  vim.schedule(function()
    for _, prov in ipairs(stale_providers) do
      M.logger.info("Updating model cache for " .. prov.name)
      prov:get_available_models_cached(M.chat_handler.state, M.options.model_cache_expiry_hours, nil, function(models)
        M.available_models[prov.name] = models
        M.chat_handler.state:refresh(M.available_providers, M.available_models)
      end)
    end
  end)
end

M.Prompt = function(params, target, model_obj, prompt, template)
  M.chat_handler:prompt(params, target, model_obj, prompt, template)
end

M.ChatNew = function(params, chat_prompt)
  M.chat_handler:chat_new(params, chat_prompt)
end

M.get_model = function(model_type)
  return M.chat_handler:get_model(model_type)
end

M.get_status_info = function()
  -- Spinner redraw during setup (model cache fetch) can trigger statusline
  -- before chat_handler exists.
  if not M.chat_handler then
    return {
      is_chat = false,
      prov = { chat = { name = "" }, command = { name = "" } },
      model = "",
      usage = nil,
    }
  end
  return M.chat_handler:get_status_info()
end

M.register_hooks = function(hooks, options)
  local acp_ui = require("parrot.acp.ui")
  -- register user commands
  for hook, _ in pairs(hooks) do
    local complete_func = nil
    if hook == "ReloadCache" then
      complete_func = function()
        return M.available_providers
      end
    elseif hook == "AcpSlashCommand" then
      complete_func = function(arg_lead)
        return acp_ui.slash_complete(M, arg_lead)
      end
    elseif hook == "AcpMode" then
      complete_func = function(arg_lead)
        return acp_ui.mode_complete(M, arg_lead)
      end
    end
    vim.api.nvim_create_user_command(options.cmd_prefix .. hook, function(params)
      M.call_hook(hook, params)
    end, { nargs = "?", range = true, desc = "Parrot LLM plugin", complete = complete_func })
  end
end

-- hook caller
M.call_hook = function(name, params)
  if M.hooks[name] ~= nil then
    return M.hooks[name](M, params)
  end
  M.logger.error("The hook '" .. name .. "' does not exist.")
end

M.add_default_commands = function(commands, hooks, options)
  local completions = {
    ChatNew = { "popup", "split", "vsplit", "tabnew" },
    ChatPaste = { "popup", "split", "vsplit", "tabnew" },
    ChatToggle = { "popup", "split", "vsplit", "tabnew" },
    Context = { "popup", "split", "vsplit", "tabnew" },
    Rewrite = M.get_prompt_keys(options),
    Append = M.get_prompt_keys(options),
    Prepend = M.get_prompt_keys(options),
  }
  -- register default commands
  for cmd, cmd_func in pairs(commands) do
    if hooks[cmd] == nil then
      vim.api.nvim_create_user_command(options.cmd_prefix .. cmd, function(params)
        M.chat_handler[cmd_func](M.chat_handler, params)
      end, {
        nargs = "?",
        range = true,
        desc = "Parrot LLM plugin: " .. cmd,
        complete = function()
          if completions[cmd] then
            return completions[cmd]
          end
          if cmd == "Model" then
            -- Detect whether we're in chat mode or command mode
            local buf = vim.api.nvim_get_current_buf()
            local file_name = vim.api.nvim_buf_get_name(buf)
            local is_chat = utils.is_chat(buf, file_name, M.options.chat_dir)
            local current_provider = M.chat_handler.state:get_provider(is_chat)
            if current_provider and M.available_models[current_provider] then
              return M.available_models[current_provider]
            end
            return {}
          elseif cmd == "Provider" then
            return M.available_providers
          end
          return {}
        end,
      })
    end
  end
end

return M
