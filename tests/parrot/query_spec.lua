local ChatHandler = require("parrot.chat_handler")
local MultiProvider = require("parrot.provider.multi_provider")

describe("ChatHandler:query curl transport", function()
  local handler, provider, original_system, call

  before_each(function()
    handler = ChatHandler:new({
      state_dir = vim.fn.tempname(),
      chat_dir = vim.fn.tempname(),
      curl_params = {},
    }, {}, { "fake" }, { fake = { "m" } }, {})
    provider = MultiProvider:new({
      name = "fake",
      endpoint = "http://127.0.0.1:1/v1/chat/completions",
      api_key = "x",
      models = { "m" },
    })
    original_system = vim.system
    call = nil
    vim.system = function(cmd, opts, on_exit)
      call = { cmd = cmd, opts = opts, on_exit = on_exit }
      return { pid = 4242 }
    end
  end)

  after_each(function()
    vim.system = original_system
  end)

  local payload = function()
    return { model = "m", stream = true, messages = { { role = "user", content = "very-secret-prompt" } } }
  end

  it("sends the payload via stdin, never via argv", function()
    handler:query(nil, provider, payload(), function() end)

    assert.equals("curl", call.cmd[1])
    local d = vim.fn.index(call.cmd, "-d")
    assert.is_true(d >= 0)
    assert.equals("@-", call.cmd[d + 2])
    assert.equals("very-secret-prompt", vim.json.decode(call.opts.stdin).messages[1].content)
    for _, arg in ipairs(call.cmd) do
      assert.is_nil(tostring(arg):find("very-secret-prompt", 1, true))
    end
  end)

  it("tracks the process in the pool while it runs", function()
    handler:query(nil, provider, payload(), function() end)
    assert.is_false(handler.pool:is_empty())
  end)

  it("reassembles lines split across chunks, strips \\r and flushes the last line at EOF", function()
    local got, exits = {}, 0
    handler:query(nil, provider, payload(), function(_, content)
      table.insert(got, content)
    end, function()
      exits = exits + 1
    end)

    local stdout = call.opts.stdout
    stdout(nil, 'data: {"choices":[{"delta":{"content":"Hel"}}]}\r\ndata: {"choi')
    stdout(nil, 'ces":[{"delta":{"content":"lo"}}]}\r\n')
    stdout(nil, 'data: {"choices":[{"delta":{"content":"!"}}]}') -- no trailing newline
    stdout(nil, nil) -- EOF
    call.on_exit({ code = 0 })

    assert.are.same({ "Hel", "lo", "!" }, got)
    assert.equals(1, exits)
    assert.is_true(handler.pool:is_empty())
  end)

  it("passes --fail-with-body and marks query errored on non-zero curl exit", function()
    local exited_qid
    handler:query(nil, provider, payload(), function() end, function(qid)
      exited_qid = qid
    end)

    assert.is_true(vim.tbl_contains(call.cmd, "--fail-with-body"))
    call.opts.stdout(nil, '{"error":{"message":"Unauthorized"}}')
    call.opts.stdout(nil, nil)
    call.on_exit({ code = 22, stderr = "" })

    assert.is_not_nil(exited_qid)
    local qt = handler.queries:get(exited_qid)
    assert.is_true(qt.error_occurred)
  end)

  it("invokes on_exit(nil) when provider:verify() fails so callers can stop spinners", function()
    local bad_provider = MultiProvider:new({
      name = "bad",
      endpoint = "http://127.0.0.1:1/v1/chat/completions",
      api_key = function()
        return false
      end,
      models = { "m" },
    })
    local called = false
    local got_qid = "unset"
    handler:query(nil, bad_provider, payload(), function() end, function(qid)
      called = true
      got_qid = qid
    end)

    assert.is_true(called)
    assert.is_nil(got_qid)
    assert.is_nil(call)
  end)
end)
