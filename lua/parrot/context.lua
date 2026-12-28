local utils = require("parrot.utils")
local futils = require("parrot.file_utils")
local logger = require("parrot.logger")
local M = {}

local uv = vim.uv or vim.loop

--- Safely resolves a user-supplied path without invoking Vim's expand() or shell evaluation.
---@param raw_path string
---@return string
local function resolve_path(raw_path)
  local path = raw_path
  if #path >= 2 and path:sub(1, 1) == '"' and path:sub(-1) == '"' then
    path = path:sub(2, -2)
  end
  if path == "~" then
    return uv.os_homedir() or path
  elseif path:sub(1, 2) == "~/" or path:sub(1, 2) == "~\\" then
    local home = uv.os_homedir()
    if home then
      return utils.path_join(home, path:sub(3))
    end
  end
  if path:match("^[/\\]") or path:match("^%a:[/\\]") then
    return path
  end
  return utils.path_join(vim.fn.getcwd(), path)
end

-- Splits a command string by literal colons.
function M.cmd_split(cmd)
  if type(cmd) ~= "string" then
    logger.warning("cmd_split: expected string input", { cmd = cmd, type = type(cmd) })
    return {}
  end
  return vim.split(cmd, ":", { plain = true })
end

-- Given a message string, only lines outside fenced code blocks that start
-- (after optional whitespace) with "@file:", "@buffer:", or "@directory:" are
-- treated as commands.
function M.insert_contexts(msg)
  if not msg then
    logger.warning("insert_contexts: received nil message")
    return ""
  end

  if type(msg) ~= "string" then
    logger.error("Invalid message for context insertion", {
      msg = msg,
      type = type(msg),
      expected = "string",
    })
    return ""
  end

  if msg == "" then
    return ""
  end

  local show_hints = false

  local ok, loaded_config = pcall(require, "parrot.config")
  if ok and loaded_config and loaded_config.loaded then
    show_hints = loaded_config.options.show_context_hints
  end

  -- Split message into lines.
  local lines = vim.split(msg, "\n", { plain = true })
  local normal_lines = {}
  local contexts = {}
  local in_code_block = false

  local function add_file_context(filepath, source_info)
    if not filepath or type(filepath) ~= "string" or filepath == "" then
      logger.warning("add_file_context: invalid filepath", { filepath = filepath })
      return false
    end

    if vim.fn.filereadable(filepath) == 1 then
      local read_ok, content = pcall(futils.read_file, filepath)
      if read_ok and content and content:match("%S") then
        local ft = vim.filetype.match({ filename = filepath, contents = vim.split(content, "\n") }) or ""
        if filepath:match("%.txt$") then
          ft = ""
        end
        content = content:gsub("\n+$", "")
        if show_hints then
          logger.notify("Attached context " .. source_info .. ": " .. vim.fs.basename(filepath))
        end
        table.insert(contexts, { content = content, filetype = ft, name = filepath })
        return true
      else
        logger.warning("Failed to read file or file is empty", {
          filepath = filepath,
          readable = vim.fn.filereadable(filepath) == 1,
        })
      end
    else
      logger.warning("File not readable", { filepath = filepath })
    end
    return false
  end

  for _, line in ipairs(lines) do
    if type(line) == "string" then
      if line:match("^%s*```") then
        in_code_block = not in_code_block
      end
      -- Check for commands at beginning of the line (outside fenced code blocks).
      local file_cmd = not in_code_block and line:match("^%s*@file:(.+)$") or nil
      local buffer_cmd = not in_code_block and line:match("^%s*@buffer:(%S+)$") or nil
      local dir_cmd = not in_code_block and line:match("^%s*@directory:(.+)$") or nil

      if file_cmd then
        local resolved = resolve_path(file_cmd)
        local attached = 0

        if resolved:find("`", 1, true) then
          logger.warning("Rejected unsafe @file path containing backticks", { path = file_cmd })
        elseif resolved:find("[*?%[]") then
          local glob_ok, files = pcall(vim.fn.glob, resolved, true, true)
          if glob_ok and type(files) == "table" and #files > 0 then
            for _, filepath in ipairs(files) do
              if vim.fn.filereadable(filepath) == 1 and add_file_context(filepath, "@file") then
                attached = attached + 1
              end
            end
          else
            logger.warning("Pattern yielded no files or failed expansion", {
              pattern = resolved,
              error = not glob_ok and files or nil,
            })
          end
        elseif vim.fn.filereadable(resolved) == 1 then
          if add_file_context(resolved, "@file") then
            attached = attached + 1
          end
        else
          logger.warning("Pattern yielded no files or failed expansion", { pattern = resolved })
        end

        -- Preserve non-directive lines such as Kotlin @file:JvmName("Foo") annotations.
        if attached == 0 and file_cmd:match("^[%a_][%w_%.]*%(") then
          table.insert(normal_lines, line)
        end
      elseif buffer_cmd then
        local buf_nr
        if tonumber(buffer_cmd) then
          buf_nr = tonumber(buffer_cmd)
        else
          buf_nr = vim.fn.bufnr(buffer_cmd)
        end

        if buf_nr and buf_nr ~= -1 and vim.api.nvim_buf_is_valid(buf_nr) and vim.api.nvim_buf_is_loaded(buf_nr) then
          local ok, result = pcall(function()
            local ft = vim.filetype.match({ buf = buf_nr }) or ""
            local buf_lines = vim.api.nvim_buf_get_lines(buf_nr, 0, -1, false)
            local name = vim.api.nvim_buf_get_name(buf_nr)
            if show_hints then
              logger.notify("Attached context @buffer: " .. vim.fs.basename(name))
            end
            return { content = table.concat(buf_lines, "\n"), filetype = ft, name = name }
          end)
          if ok and result then
            table.insert(contexts, result)
          else
            logger.warning("Failed to read buffer", {
              buffer_cmd = buffer_cmd,
              buf_nr = buf_nr,
              error = result,
            })
          end
        else
          logger.warning("Buffer not valid, loaded, or found", {
            buffer_cmd = buffer_cmd,
            buf_nr = buf_nr,
            valid = buf_nr and vim.api.nvim_buf_is_valid(buf_nr),
            loaded = buf_nr and vim.api.nvim_buf_is_loaded(buf_nr),
          })
        end
      elseif dir_cmd then
        local dir_path = resolve_path(dir_cmd)
        if dir_path:find("`", 1, true) then
          logger.warning("Rejected unsafe @directory path containing backticks", { path = dir_cmd })
        elseif vim.fn.isdirectory(dir_path) == 1 then
          local entries = {}
          for name, kind in vim.fs.dir(dir_path) do
            if not name:match("^%.") and (kind == "file" or kind == "link") then
              table.insert(entries, name)
            end
          end
          table.sort(entries)
          local label = "@directory: " .. vim.fs.basename(dir_path)
          for _, name in ipairs(entries) do
            add_file_context(utils.path_join(dir_path, name), label)
          end
        else
          logger.warning("Directory not found or not accessible", {
            dir_path = dir_path,
            exists = vim.fn.isdirectory(dir_path),
          })
        end
      else
        -- Regular line, include in the message.
        table.insert(normal_lines, line)
      end
    else
      logger.warning("insert_contexts: invalid line type", { line = line, type = type(line) })
    end
  end

  -- Reassemble the base message.
  local base = table.concat(normal_lines, "\n")
  base = base:gsub("[\n\r]+$", "")

  if #contexts == 0 then
    return base
  end

  -- Append each context as its own code block.
  local result_parts = { base } -- Start with the base message

  for _, ctx in ipairs(contexts) do
    -- Ensure context is valid and content isn't just whitespace
    if type(ctx) == "table" and ctx.content and type(ctx.content) == "string" and ctx.content:match("%S") then
      -- Use full name/path as header
      local code_block_header = ctx.name or "Unknown file"
      local code_block_content
      if ctx.filetype and ctx.filetype ~= "" then
        code_block_content = "```" .. ctx.filetype .. "\n" .. ctx.content .. "\n```"
      else
        code_block_content = "```\n" .. ctx.content .. "\n```"
      end
      table.insert(result_parts, "\n\n" .. code_block_header .. "\n" .. code_block_content)
    else
      logger.debug("Skipping invalid context", { ctx = ctx })
    end
  end
  return table.concat(result_parts, "")
end

return M
