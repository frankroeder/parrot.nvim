local logger = require("parrot.logger")
local utils = require("parrot.utils")

-- MultiProvider class - A universal provider based on OpenAI's API format
-- This provider is designed to work with OpenAI and other OpenAI-compatible APIs
-- that follow the OpenAI chat completions standard.
---@class MultiProvider
---@field endpoint string
---@field api_key string|table|function
---@field model_endpoint string|table|function
---@field models table
---@field name string
---@field headers function|table
---@field _curl_params table
---@field preprocess_payload_func function
---@field process_stdout_func function
---@field process_onexit_func function
---@field extract_usage_func function
---@field resolve_api_key_func function
---@field curl_params_func function
---@field get_available_models_func function
local MultiProvider = {}
MultiProvider.__index = MultiProvider

-- How long a command-table api_key may run before it is killed.
MultiProvider.api_key_command_timeout_ms = 10000

-- Default OpenAI-style implementation
local defaults = {
  headers = function(self)
    return {
      ["Content-Type"] = "application/json",
      ["Authorization"] = "Bearer " .. self.api_key,
    }
  end,

  preprocess_payload = function(payload)
    for _, message in ipairs(payload.messages) do
      message.content = message.content:gsub("^%s*(.-)%s*$", "%1")
    end

    -- OpenAI reasoning models (o1, o3, o4) have specific parameter requirements
    -- These models don't support system prompts or certain sampling parameters
    -- See: https://platform.openai.com/docs/guides/reasoning
    if payload.model and string.match(payload.model, "^o[134]") then
      -- Remove system prompt as it's not supported by reasoning models
      if payload.messages[1] and payload.messages[1].role == "system" then
        table.remove(payload.messages, 1)
      end
      -- Set fixed values for parameters that reasoning models don't support
      payload.temperature = 1
      payload.top_p = 1
      payload.presence_penalty = 0
      payload.frequency_penalty = 0
      payload.logprobs = nil
      payload.logit_bias = nil
      payload.top_logprobs = nil
    end

    return payload
  end,

  process_stdout = function(response)
    if not response or response == "" then
      return nil
    end

    -- Remove the "data: " prefix if present
    local json_str = response:gsub("^data:%s*", "")
    if json_str == "[DONE]" then
      return nil
    end

    local success, decoded = pcall(vim.json.decode, json_str)
    if success then
      if decoded.error then
        logger.error("API Error: " .. (decoded.error.message or tostring(decoded.error)))
        return nil
      end

      if decoded.choices and decoded.choices[1] and decoded.choices[1].delta and decoded.choices[1].delta.content then
        return decoded.choices[1].delta.content
      elseif decoded.type == "response.output_text.delta" and type(decoded.delta) == "string" then
        -- OpenAI / xAI Responses API streaming
        return decoded.delta
      elseif decoded.message and decoded.message.content then
        return decoded.message.content
      elseif decoded.delta and decoded.delta.type == "text_delta" and decoded.delta.text then
        return decoded.delta.text
      end
    end

    return nil
  end,

  process_onexit = function(response)
    if not response or response == "" then
      return nil
    end

    local json_str = response:gsub("^data:%s*", "")
    if json_str == "[DONE]" then
      return nil
    end

    local success, decoded = pcall(vim.json.decode, json_str)
    if not success then
      -- Log decode errors in debug mode to help with troubleshooting
      logger.debug("Failed to decode API response: " .. json_str, { error = decoded })
      return nil
    end

    if decoded.error then
      logger.error("Provider error: " .. (decoded.error.message or tostring(decoded.error)))
      return nil
    end

    if decoded.choices and decoded.choices[1] and decoded.choices[1].message then
      return decoded.choices[1].message.content
    elseif decoded.message and decoded.message.content then
      return decoded.message.content
    elseif decoded.content and decoded.content[1] and decoded.content[1].text then
      return decoded.content[1].text
    elseif decoded.output and type(decoded.output) == "table" then
      -- OpenAI / xAI Responses API non-streaming output
      local texts = {}
      for _, item in ipairs(decoded.output) do
        if item.type == "message" and type(item.content) == "table" then
          for _, part in ipairs(item.content) do
            if part.text and (part.type == "output_text" or part.type == "text") then
              table.insert(texts, part.text)
            end
          end
        end
      end
      if #texts > 0 then
        return table.concat(texts)
      end
    end

    return nil
  end,

  -- Pulls token counts out of a streamed chunk or a final response.
  -- Fields are reported piecemeal by some APIs (Anthropic sends input tokens in
  -- `message_start` and output tokens in `message_delta`), so any subset may be returned.
  extract_usage = function(response)
    if not response or response == "" then
      return nil
    end

    local json_str = response:gsub("^data:%s*", "")
    if json_str == "[DONE]" then
      return nil
    end

    local success, decoded = pcall(vim.json.decode, json_str)
    if not success or type(decoded) ~= "table" then
      return nil
    end

    -- Gemini reports usage under a different key
    local meta = decoded.usageMetadata
    if type(meta) == "table" then
      return {
        prompt_tokens = meta.promptTokenCount,
        completion_tokens = meta.candidatesTokenCount,
        total_tokens = meta.totalTokenCount,
      }
    end

    local usage = decoded.usage or (type(decoded.message) == "table" and decoded.message.usage)
    if type(usage) ~= "table" then
      return nil
    end

    return {
      -- OpenAI-style names first, then Anthropic's, then the Responses API's
      prompt_tokens = usage.prompt_tokens or usage.input_tokens,
      completion_tokens = usage.completion_tokens or usage.output_tokens,
      total_tokens = usage.total_tokens,
    }
  end,

  resolve_api_key = function(self, api_key)
    -- Allow api_key to be provided as a function that returns the key or table
    if type(api_key) == "function" then
      local ok, result = pcall(api_key)
      if not ok then
        logger.error("Error executing api_key function for provider " .. self.name .. ": " .. tostring(result))
        return false
      end
      return self:resolve_api_key(result)
    end

    if type(api_key) == "table" then
      -- reject empty command tables
      if #api_key == 0 then
        logger.error("Error verifying API key for provider " .. self.name .. ": empty command table")
        return false
      end

      -- Validate that all table elements are strings
      for i, arg in ipairs(api_key) do
        if type(arg) ~= "string" then
          logger.error(
            "Error verifying API key for provider " .. self.name .. ": command argument " .. i .. " is not a string"
          )
          return false
        end
      end

      -- argv only: joining with spaces would run a shell and split arguments
      local timeout = self.api_key_command_timeout_ms or MultiProvider.api_key_command_timeout_ms
      local ok, system_obj = pcall(vim.system, api_key, { text = true })
      if not ok or not system_obj then
        logger.error(
          "Error verifying API key for provider " .. self.name .. ": failed to execute command: " .. tostring(system_obj)
        )
        return false
      end

      local completed = system_obj:wait(timeout)
      if not completed or completed.code ~= 0 then
        logger.error(
          "Error verifying API key for provider " .. self.name .. ": command failed or timed out"
        )
        return false
      end

      local resolved_key = (completed.stdout or ""):gsub("%s+$", ""):gsub("^%s+", "")
      if resolved_key == "" then
        logger.error("Error verifying API key for provider " .. self.name .. ": command returned empty result")
        return false
      end

      return resolved_key
    elseif type(api_key) == "string" and api_key:match("%S") then
      -- Trim surrounding whitespace from API key
      return api_key:gsub("^%s*(.-)%s*$", "%1")
    else
      logger.error("Error with API key for provider " .. self.name .. ": API key is nil, empty, or whitespace-only")
      return false
    end
  end,

  get_available_models = function(self, args, callback)
    local parse = function(response)
      local ids = {}
      response = response or ""
      self:process_onexit(response)
      local success, decoded = pcall(vim.json.decode, response)
      if success and decoded.models then
        for _, item in ipairs(decoded.models) do
          if item.name then
            table.insert(ids, string.sub(item.name, 8))
          else
            table.insert(ids, item.id)
          end
        end
      elseif success and decoded.data then
        for _, item in ipairs(decoded.data) do
          table.insert(ids, item.id)
        end
      end
      return ids
    end

    local safe_args, cleanup = utils.prepare_curl_args(args)
    local cmd = { "curl", unpack(safe_args) }
    if not callback then
      local ok, res = pcall(function()
        return vim.system(cmd, { text = true }):wait(5000)
      end)
      cleanup()
      return parse(ok and res and res.stdout or "")
    end
    local ok = pcall(vim.system, cmd, { text = true, timeout = 5000 }, function(res)
      cleanup()
      -- on_exit runs in a fast event; parse (user process_onexit) and callback on the main loop
      vim.schedule(function()
        callback(parse(res.stdout))
      end)
    end)
    if not ok then
      cleanup()
      vim.schedule(function()
        callback(self.models)
      end)
    end
    return {}
  end,
}

-- Creates a new MultiProvider instance
---@param config table
---@return MultiProvider
function MultiProvider:new(config)
  local self = setmetatable({}, MultiProvider)

  -- Validate required fields
  assert(config.name, "Provider name is required")
  assert(config.endpoint, "Provider endpoint is required")
  assert(config.api_key, "Provider API key is required")
  assert(config.model or config.models, "Provider model(s) are required")

  -- Basic configuration
  self.name = config.name
  self.endpoint = config.endpoint
  self.model_endpoint = config.model_endpoint or ""
  self._api_key_source = config.api_key
  self.api_key = config.api_key
  if config.model then
    self.models = type(config.model) == "string" and { config.model } or config.model
  else
    self.models = config.models
  end

  -- Provider-specific curl parameters
  self._curl_params = config.curl_params or {}

  -- Function overrides (use defaults if not provided)
  self.headers = config.headers or defaults.headers
  self.preprocess_payload_func = config.preprocess_payload or defaults.preprocess_payload
  self.process_stdout_func = config.process_stdout or defaults.process_stdout
  self.process_onexit_func = config.process_onexit or defaults.process_onexit
  self.extract_usage_func = config.extract_usage or defaults.extract_usage
  self.resolve_api_key_func = config.resolve_api_key or defaults.resolve_api_key
  self.get_available_models_func = config.get_available_models or defaults.get_available_models

  self:validate_config()
  return self
end

function MultiProvider:online_model_fetching()
  return self.model_endpoint and self.model_endpoint ~= ""
end

-- Validates the MultiProvider configuration
function MultiProvider:validate_config()
  local logger = require("parrot.logger")

  -- Validate endpoint format (allow functions)
  if type(self.endpoint) == "string" and not self.endpoint:match("^https?://") then
    logger.error("Invalid endpoint format for provider", {
      method = "MultiProvider:validate_config",
      provider = self.name,
      endpoint = self.endpoint,
      expected = "URL must start with http:// or https://",
    })
    error("Invalid endpoint format: " .. self.endpoint .. " for provider " .. self.name)
  elseif type(self.endpoint) ~= "string" and type(self.endpoint) ~= "function" then
    logger.error("Invalid endpoint type for provider", {
      method = "MultiProvider:validate_config",
      provider = self.name,
      endpoint_type = type(self.endpoint),
      expected = "Endpoint must be a string (URL) or function",
    })
    error("Endpoint must be a string or function for provider " .. self.name)
  end

  -- Validate model endpoint format if provided (allow functions)
  if self:online_model_fetching() then
    if type(self.model_endpoint) == "string" and not self.model_endpoint:match("^https?://") then
      logger.error("Invalid model endpoint format for provider", {
        method = "MultiProvider:validate_config",
        provider = self.name,
        model_endpoint = self.model_endpoint,
        expected = "URL must start with http:// or https://",
      })
      error("Invalid model endpoint format: " .. self.model_endpoint .. " for provider " .. self.name)
    elseif type(self.model_endpoint) ~= "string" and type(self.model_endpoint) ~= "function" then
      logger.error("Invalid model endpoint type for provider", {
        method = "MultiProvider:validate_config",
        provider = self.name,
        model_endpoint_type = type(self.model_endpoint),
        expected = "Model endpoint must be a string (URL) or function",
      })
      error("Model endpoint must be a string or function for provider " .. self.name)
    end
  end

  -- Validate models
  if type(self.models) ~= "table" then
    logger.error("Invalid models configuration for provider", {
      method = "MultiProvider:validate_config",
      provider = self.name,
      models_type = type(self.models),
      models_value = self.models,
      expected = "Models must be provided as a table/array",
    })
    error("Models must be provided as a table for provider " .. self.name)
  end

  -- Validate models table is not empty
  if #self.models == 0 then
    logger.error("Empty models configuration for provider", {
      method = "MultiProvider:validate_config",
      provider = self.name,
      models = self.models,
      expected = "Models table must contain at least one model",
    })
    error("Models table cannot be empty for provider " .. self.name)
  end

  -- Validate headers if provided
  if self.headers ~= nil and type(self.headers) ~= "function" and type(self.headers) ~= "table" then
    logger.error("Invalid headers type for provider", {
      method = "MultiProvider:validate_config",
      provider = self.name,
      headers_type = type(self.headers),
      expected = "Headers must be a function or table",
    })
    error("Headers must be a function or table for provider " .. self.name)
  end

  -- Validate curl_params if provided
  if type(self._curl_params) ~= "table" then
    logger.error("Invalid curl_params type for provider", {
      method = "MultiProvider:validate_config",
      provider = self.name,
      curl_params_type = type(self._curl_params),
      expected = "curl_params must be a table",
    })
    error("curl_params must be a table for provider " .. self.name)
  end
  -- vim.system takes argv, so every param must be a single string (or number)
  for i, param in ipairs(self._curl_params) do
    if type(param) ~= "string" and type(param) ~= "number" then
      error("curl_params[" .. i .. "] must be a string or number for provider " .. self.name)
    end
  end
end

function MultiProvider:set_model(model)
  self._model = model
end

-- Resolve endpoint string (handles function endpoints)
---@return string|nil
function MultiProvider:get_endpoint()
  if type(self.endpoint) == "function" then
    local ok, result = pcall(self.endpoint, self)
    if not ok then
      logger.error("Error executing endpoint function for provider " .. self.name .. ": " .. tostring(result))
      return nil
    end
    return result
  end
  return self.endpoint
end

-- Preprocesses the payload before sending to the API.
-- /v1/responses expects `input` instead of `messages`.
---@param payload table
---@return table
function MultiProvider:preprocess_payload(payload)
  local result = self.preprocess_payload_func(payload)
  local endp = self:get_endpoint()
  if type(endp) == "string" and endp:find("/responses", 1, true) and result.messages then
    result.input = result.messages
    result.messages = nil
  end
  return result
end

-- Provider curl params followed by the headers as `-H "k: v"` pairs
---@return table
function MultiProvider:header_args()
  local args = vim.list_extend({}, self._curl_params)
  local hdrs = type(self.headers) == "function" and self.headers(self) or (self.headers or {})
  for k, v in pairs(hdrs) do
    table.insert(args, "-H")
    -- HTTP headers should always be strings, but handle edge cases defensively
    local header_value
    if type(v) == "table" then
      logger.warning("Header value is a table, this is likely a configuration error", {
        provider = self.name,
        header = k,
        value = v,
      })
      header_value = table.concat(v, " ")
    else
      header_value = tostring(v)
    end
    table.insert(args, k .. ": " .. header_value)
  end
  return args
end

-- Returns the curl parameters for the API request
---@return table
function MultiProvider:curl_params()
  local key_source = (type(self._api_key_source) == "table" or type(self._api_key_source) == "function")
      and self._api_key_source
    or self.api_key
  local api_key = self:resolve_api_key(key_source)
  if not api_key then
    return {}
  end
  -- headers concatenate self.api_key; a command table or function must already be a string
  if type(api_key) == "string" then
    self.api_key = api_key
  end

  -- Handle endpoint as function or string
  local endp
  if type(self.endpoint) == "function" then
    local ok, result = pcall(self.endpoint, self)
    if not ok then
      logger.error("Error executing endpoint function for provider " .. self.name .. ": " .. tostring(result))
      return {}
    end
    endp = result
  else
    endp = self.endpoint
  end

  -- Validate the resolved endpoint
  if type(endp) ~= "string" or endp == "" then
    logger.error("Invalid endpoint resolved for provider " .. self.name .. ": " .. tostring(endp))
    return {}
  end

  local args = {
    endp,
  }

  return vim.list_extend(args, self:header_args())
end

-- Verifies the API key or executes a routine to retrieve it
---@return boolean
function MultiProvider:verify()
  local key_source = (type(self._api_key_source) == "table" or type(self._api_key_source) == "function")
      and self._api_key_source
    or self.api_key
  local resolved_key = self:resolve_api_key(key_source)
  if resolved_key then
    self.api_key = resolved_key
    return true
  end
  return false
end

-- Resolves an API key, supporting string, table(task), or function generators
---@param api_key string|table|function
---@return string|false trimmed or resolved API key, or false on error
function MultiProvider:resolve_api_key(api_key)
  return self.resolve_api_key_func(self, api_key)
end

-- Processes the stdout from the API response
---@param response string
---@return string|nil
function MultiProvider:process_stdout(response)
  return self.process_stdout_func(response)
end

-- Processes the onexit event from the API response
---@param res string
function MultiProvider:process_onexit(res)
  return self.process_onexit_func(res)
end

-- Extracts token usage from a streamed chunk or a final response
---@param response string
---@return table|nil # { prompt_tokens?, completion_tokens?, total_tokens? }
function MultiProvider:extract_usage(response)
  return self.extract_usage_func(response)
end

-- Returns the list of available models
---@param callback? fun(models: string[])
---@return string[]
function MultiProvider:get_available_models(callback)
  if self:online_model_fetching() and self:verify() then
    -- Handle model_endpoint as function or string/table
    local args
    if type(self.model_endpoint) == "function" then
      local ok, result = pcall(self.model_endpoint, self)
      if not ok then
        logger.error("Error executing model_endpoint function for provider " .. self.name .. ": " .. tostring(result))
        if callback then
          callback(self.models)
        end
        return self.models
      end
      args = type(result) == "table" and result or { result }
    else
      args = type(self.model_endpoint) == "table" and self.model_endpoint or { self.model_endpoint }
    end

    -- copy: a static model_endpoint table must not grow with every fetch
    args = vim.list_extend(vim.list_extend({}, args), self:header_args())

    -- user-provided functions (README examples) are synchronous and ignore the callback
    if self.get_available_models_func ~= defaults.get_available_models then
      local ids = self.get_available_models_func(self, args)
      if callback then
        callback(ids)
      end
      return ids
    end
    return self.get_available_models_func(self, args, callback)
  end
  if callback then
    callback(self.models)
  end
  return self.models
end

-- Returns the list of available models with caching support
---@param state table # State object for caching
---@param cache_expiry_hours number # Cache expiry time in hours
---@param spinner table|nil # Optional spinner for loading indication
---@param callback? fun(models: string[]) # Fetch asynchronously and pass the models to callback
---@return string[] # The models, or {} when fetching asynchronously
function MultiProvider:get_available_models_cached(state, cache_expiry_hours, spinner, callback)
  local async = callback ~= nil
  callback = callback or function() end
  -- Only use caching if model_endpoint is configured
  -- otherwise return fallback models
  if not self:online_model_fetching() then
    callback(self.models)
    return self.models
  end

  -- Generate endpoint hash for cache validation
  local endpoint_hash = utils.generate_endpoint_hash(self)

  -- Try to get from cache first
  -- Note: cache_expiry_hours = 0 means "never expire, use cached models forever"
  local cached_models = state:get_cached_models(self.name, cache_expiry_hours, endpoint_hash)
  if cached_models then
    callback(cached_models)
    return cached_models
  end

  -- Cache miss or expired - fetch fresh models only if expiry > 0
  -- When cache_expiry_hours = 0, only fetch if no cache exists (first time setup)
  if spinner then
    spinner:start("Fetching models for " .. self.name .. "...")
  end

  local function finish(fresh_models)
    if spinner then
      spinner:stop()
    end

    -- Ensure we always have models - fallback to static if fresh fetch failed
    if not fresh_models or #fresh_models == 0 then
      fresh_models = self.models
    end

    -- Cache the fresh models if we successfully fetched from API and they differ from static
    if #fresh_models > 0 and not vim.deep_equal(fresh_models, self.models) then
      state:set_cached_models(self.name, fresh_models, endpoint_hash)
      state:save()
    end
    callback(fresh_models)
    return fresh_models
  end

  if async then
    self:get_available_models(finish)
    return {}
  end
  return finish(self:get_available_models())
end

return MultiProvider
