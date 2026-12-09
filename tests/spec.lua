vim.opt.rtp:prepend(vim.env.MENTOR_ROOT)
vim.o.columns, vim.o.lines = 120, 40
vim.cmd.cd(vim.env.MENTOR_FIXTURE)
local mentor = require("mentor")
local security = require("mentor.security")
local context = require("mentor.context")
local insert = require("mentor.insert")
local provider = require("mentor.provider")
local ui = require("mentor.ui")
local chat = require("mentor.chat")
local memory = require("mentor.memory")
local util = require("mentor.util")
local fixture, server, work = vim.env.MENTOR_FIXTURE, vim.env.MENTOR_SERVER, vim.env.MENTOR_WORK
local passed, failed = 0, 0
local notices = {}
vim.notify = function(message)
  notices[#notices + 1] = message
end

local function eq(actual, expected, message)
  if not vim.deep_equal(actual, expected) then
    error(message or ("expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual)), 2)
  end
end
local function await(predicate, message, timeout)
  if not vim.wait(timeout or 5000, predicate, 10) then
    error(message or "timed out", 2)
  end
end
local function stats()
  local result = vim
    .system({ "curl", "-q", "--silent", "--max-time", "2", server .. "/stats" }, { text = true })
    :wait()
  return vim.json.decode(result.stdout).requests
end
local function config(overrides)
  return require("mentor.config").resolve(vim.tbl_deep_extend("force", {
    provider = {
      endpoint = server .. "/responses",
      allow_insecure_localhost = true,
      api_key_env = "MENTOR_TEST_KEY",
      env_file = work .. "/key.env",
      timeout_ms = 4000,
    },
    limits = { cooldown_ms = 1 },
    observer = { debounce_ms = 20 },
    memory = { dir = work .. "/memory" },
  }, overrides or {}))
end
local function setup(overrides)
  mentor.setup(config(overrides))
  return mentor._state.config
end
local function edit(name)
  ui.close()
  vim.cmd.edit(vim.fn.fnameescape(fixture .. "/" .. (name or "main.lua")))
  vim.bo.filetype = "lua"
  vim.api.nvim_win_set_cursor(0, { math.min(3, vim.api.nvim_buf_line_count(0)), 2 })
  return vim.api.nvim_get_current_buf()
end
local function collect(buf, opts, c)
  local done, snapshot, err = false
  context.collect(buf, opts or {}, c or mentor._state.config, function(s, e)
    snapshot, err, done = s, e, true
  end)
  await(function()
    return done
  end, "context collection stalled")
  return snapshot, err
end
local function check(path, c)
  local done, allowed, reason = false
  security.check(fixture .. "/" .. path, fixture, c or mentor._state.config, function(a, r)
    allowed, reason, done = a, r, true
  end)
  await(function()
    return done
  end)
  return allowed, reason
end
local function key(name)
  local mapping = vim.fn.maparg(name, "n", false, true)
  assert(type(mapping.callback) == "function", "missing key " .. name)
  mapping.callback()
end
local function request(opts)
  mentor.request("hint", opts)
  await(function()
    return ui.current ~= nil
  end, "preview missing")
  return ui.current
end
local function transport(path, api)
  local done, result, text = false, nil, ""
  local c = config({ provider = { endpoint = server .. path, api = api or "responses" } })
  provider.request({ model = "fixture", stream = true, input = "test" }, c, {
    delta = function(delta)
      text = text .. delta
    end,
    done = function(value)
      result, done = value, true
    end,
  })
  await(function()
    return done
  end, "transport did not finish")
  return result, text
end
local function test(name, fn)
  mentor.cancel(true)
  ui.close()
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name .. ": " .. tostring(err))
  end
  mentor.cancel(true)
  ui.close()
  vim.bo.modified = false
end

test("configuration rejects invalid limits and modes", function()
  eq(pcall(config, { mode = "autopilot" }), false)
  eq(pcall(config, { limits = { requests_per_session = 0 } }), false)
  eq(pcall(config, { context = { max_bytes = "large" } }), false)
  eq(pcall(config, { privacy = { redact_secrets = "no" } }), false)
  eq(pcall(config, { privacy = { ignore = { 42 } } }), false)
  eq(pcall(config, { provider = { api_key_env = "INVALID NAME" } }), false)
  eq(pcall(config, { memory = { dir = false } }), false)
end)
test("endpoint validation blocks credentials, public HTTP and header injection", function()
  for _, endpoint in ipairs({
    "http://example.com/v1/responses",
    "https://user:pass@example.com/v1",
    "https://example.com/v1?key=x",
    "https://example.com/v1\r\nX: y",
    "file:///etc/passwd",
    "https://example.com:99999/api",
  }) do
    eq(security.endpoint(config({ provider = { endpoint = endpoint } })), nil)
  end
  assert(security.endpoint(config()))
end)
test("dotenv is parsed as data without exporting or executing it", function()
  local c = setup()
  eq(security.key(c), "test-key-not-real")
  eq(vim.env.MENTOR_TEST_KEY, nil)
  local file = work .. "/injection.env"
  vim.fn.writefile({ "MENTOR_TEST_KEY=$(touch /tmp/mentor-must-not-exist)" }, file)
  local _, err = security.key(config({ provider = { env_file = file } }))
  assert(err)
end)
test("secret paths, symlink escapes and ignore policies are denied", function()
  setup()
  for _, path in ipairs({ ".env", "key.pem", "escape.lua", "ignored.lua", "blocked.lua", "private/code.lua" }) do
    local allowed = check(path)
    eq(allowed, false, "unexpected permission for " .. path)
  end
  eq(check("main.lua"), true)
  eq(security.path(fixture .. "/escape-dir/new-unsaved.lua", fixture, mentor._state.config), false)
end)
test("repository privacy root wins over nested package manifests", function()
  setup()
  vim.cmd.edit(vim.fn.fnameescape(fixture .. "/nested/main.lua"))
  eq(util.root(0), fixture)
end)
test("Git ignore applies even to tracked files and unreadable mentor policies fail closed", function()
  setup()
  eq(vim.system({ "git", "-C", fixture, "add", "-f", "ignored.lua" }):wait().code, 0)
  eq(check("ignored.lua"), false)
  local original = util.read(fixture .. "/.mentorignore", 32768)
  vim.fn.writefile({ string.rep("#", 32769) }, fixture .. "/.mentorignore")
  local allowed = check("main.lua")
  vim.fn.writefile(vim.split(original, "\n", { plain = true }), fixture .. "/.mentorignore")
  eq(allowed, false)
end)
test("redaction covers configured key, assignments and token formats", function()
  local c = setup()
  local output, count = security.redact(
    'password = "hello"\nOPENAI_API_KEY = "test-key-not-real"\nBearer sk-proj-fixture-secret\nghp_fixturesecret\nhttps://user:password@example.com/x',
    c
  )
  assert(count >= 5)
  for _, secret in ipairs({ "hello", "test-key-not-real", "sk-proj", "ghp_fixture", "user:password" }) do
    assert(not output:find(secret, 1, true))
  end
end)
test("current Lua function is bounded by Tree-sitter", function()
  setup()
  local snapshot = assert(collect(edit()))
  eq(snapshot.context.scope, "treesitter")
  eq(snapshot.context.first, 2)
  eq(snapshot.context.last, 4)
  assert(snapshot.context.code:find("L3:", 1, true))
  assert(not snapshot.context.code:find("return mean", 1, true))
end)
test("line selections, diagnostics and explicit related files retain evidence", function()
  setup()
  local buf = edit()
  local ns = vim.api.nvim_create_namespace("test-diagnostics")
  vim.diagnostic.set(
    ns,
    buf,
    { { lnum = 2, col = 0, severity = 1, message = "nil access", source = "fixture" } }
  )
  local snapshot = assert(
    collect(buf, { range = { 3, 3 }, includes = { fixture .. "/helper.lua", fixture .. "/blocked.lua" } })
  )
  eq(snapshot.context.first, 3)
  eq(#snapshot.context.diagnostics, 1)
  eq(#snapshot.context.related, 1)
  eq(snapshot.context.related[1].file, "helper.lua")
  vim.diagnostic.reset(ns)
end)
test("LSP document symbol fallback works without a parser", function()
  local c = setup()
  local original, get_clients = vim.lsp.buf_request_all, vim.lsp.get_clients
  local node = vim.treesitter.get_node
  vim.treesitter.get_node = function()
    return nil
  end
  vim.lsp.get_clients = function()
    return { { id = 1 } }
  end
  vim.lsp.buf_request_all = function(_, _, _, cb)
    vim.schedule(function()
      cb({ [1] = { result = { { kind = 12, range = { start = { line = 1 }, ["end"] = { line = 3 } } } } } })
    end)
    return function() end
  end
  local snapshot, err = collect(edit(), {}, c)
  vim.lsp.buf_request_all, vim.lsp.get_clients, vim.treesitter.get_node = original, get_clients, node
  assert(snapshot, err)
  eq(snapshot.context.scope, "LSP document symbol")
end)
test("real stdio LSP supplies symbol boundaries and safe project-local definitions", function()
  local c = setup({ context = { include_definition = true, lsp_timeout_ms = 1500 } })
  local buf = edit()
  vim.bo[buf].filetype = "mentor_fixture"
  local client_id = assert(vim.lsp.start({
    name = "mentor-test-lsp",
    cmd = { "python3", vim.env.MENTOR_ROOT .. "/tests/lsp_server.py", fixture },
    root_dir = fixture,
  }, { bufnr = buf }))
  await(function()
    local client = vim.lsp.get_client_by_id(client_id)
    return client and client.initialized
  end)
  local snapshot, err = collect(buf, {}, c)
  vim.lsp.stop_client(client_id, true)
  vim.bo[buf].filetype = "lua"
  assert(snapshot, err)
  eq(snapshot.context.scope, "LSP document symbol")
  eq(snapshot.context.first, 2)
  eq(#snapshot.context.related, 1)
  eq(snapshot.context.related[1].file, "helper.lua")
  eq(snapshot.context.related[1].origin, "LSP definition under cursor")
end)
test("function references start at its declaration and stay inside allowed files", function()
  local c = setup()
  local buf = edit()
  local id = assert(vim.lsp.start({
    name = "mentor-test-references",
    cmd = { "python3", vim.env.MENTOR_ROOT .. "/tests/lsp_server.py", fixture },
    root_dir = fixture,
  }, { bufnr = buf }))
  await(function()
    return vim.lsp.get_client_by_id(id).initialized
  end)
  local snapshot, err = collect(buf, { focus = "function", references = true, cursor = 3, column = 9 }, c)
  vim.lsp.stop_client(id, true)
  assert(snapshot, err)
  eq(snapshot.context.target, { kind = "function", name = "mean" })
  eq(
    vim.tbl_map(function(source)
      return { source.file, source.line, source.origin }
    end, snapshot.context.related),
    {
      { "caller.lua", 1, "LSP reference" },
      { "main.lua", 5, "LSP reference" },
    }
  )
end)
test("symbol requests preserve the initiating position and convert UTF-8 byte offsets for LSP", function()
  setup()
  local buf = edit("symbol.lua")
  local id = assert(vim.lsp.start({
    name = "mentor-test-symbol",
    cmd = { "python3", vim.env.MENTOR_ROOT .. "/tests/lsp_server.py", fixture },
    root_dir = fixture,
  }, { bufnr = buf }))
  await(function()
    return vim.lsp.get_client_by_id(id).initialized
  end)
  vim.api.nvim_win_set_cursor(0, { 2, #'local result = "é" .. ' })
  assert(mentor.request("symbol"))
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  await(function()
    return ui.current ~= nil
  end)
  vim.lsp.stop_client(id, true)
  local snapshot = mentor._state.last.snapshot
  eq(snapshot.context.target, { kind = "symbol", name = "one" })
  eq(#snapshot.context.related, 1)
  eq(snapshot.context.related[1].file, "helper.lua")
  key("q")
end)
test("Git diff is bounded disk evidence and does not misrepresent unsaved edits", function()
  local c = setup({ context = { git_diff = true } })
  local buf = edit()
  local path = fixture .. "/main.lua"
  local original = assert(util.read(path, 4096))
  eq(vim.system({ "git", "-C", fixture, "add", "main.lua" }):wait().code, 0)
  vim.fn.writefile(vim.split(original:gsub("\n$", "") .. "\n-- disk change", "\n", { plain = true }), path)
  vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "  return 0 -- unsaved change" })
  local snapshot, err = collect(buf, { range = { 2, 4 } }, c)
  vim.fn.writefile(vim.split(original:gsub("\n$", ""), "\n", { plain = true }), path)
  vim.cmd.edit({ bang = true })
  assert(snapshot, err)
  assert(snapshot.context.diff:find("disk change", 1, true))
  assert(not snapshot.context.diff:find("unsaved change", 1, true))
  assert(snapshot.context.code:find("unsaved change", 1, true))
end)
test("oversized and private-key buffers fail before transmission", function()
  local c = setup({ context = { max_lines = 5 } })
  local buf = edit()
  local snapshot = collect(buf, { range = { 1, 6 } }, c)
  -- The fixture has five lines: extend it to test the configured boundary.
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d", "e", "f" })
  snapshot = collect(buf, { range = { 1, 6 } }, c)
  eq(snapshot, nil)
  vim.api.nvim_buf_set_lines(
    buf,
    0,
    -1,
    false,
    { "-----BEGIN PRIVATE KEY-----", "private", "-----END PRIVATE KEY-----" }
  )
  eq(collect(buf, {}, c), nil)
  vim.cmd.edit({ bang = true })
end)
test("SSE parser survives every possible split including UTF-8", function()
  local raw =
    'data: {"type":"response.output_text.delta","delta":"Питання L3?"}\r\n\r\ndata: {"type":"response.completed","response":{}}\n\n'
  for split = 1, #raw do
    local output = ""
    local p = provider.parser("responses", function(delta)
      output = output .. delta
    end)
    p.feed(raw:sub(1, split))
    p.feed(raw:sub(split + 1))
    p.finish()
    eq(output, "Питання L3?")
    eq(p.completed, true)
    eq(p.error, nil)
  end
end)
test("malformed SSE schemas and terminal control text cannot execute anything", function()
  local p = provider.parser("chat", function() end)
  p.feed('data: {"choices": 7}\n\n')
  assert(p.error)
  local response = provider.parser("responses", function() end)
  response.feed('data: {"type":"response.completed","response":{"output":7,"usage":7}}\n\n')
  eq(response.usage, {})
  eq(util.safe_text("\27[31m:!touch /tmp/not-executed\nL3?"), "[31m:!touch /tmp/not-executed\nL3?")
end)
test("real curl streams Responses and Chat-compatible output", function()
  local result, text = transport("/responses")
  eq(result.error, nil)
  eq(result.text, text)
  eq(result.usage.output_tokens, 20)
  local chat = transport("/chat", "chat")
  eq(chat.error, nil)
  assert(chat.text:find("L3", 1, true))
  eq(stats()[#stats()].authenticated, true)
end)
test("HTTP failures are actionable and do not echo untrusted provider messages", function()
  for _, status in ipairs({ 401, 403, 404, 429, 500 }) do
    local result = transport("/error/" .. status)
    assert(result.error)
    assert(not result.error:find("untrusted", 1, true))
  end
end)
test("truncated, malformed and incomplete streams fail explicitly", function()
  for _, path in ipairs({ "/truncated", "/malformed", "/incomplete" }) do
    local result = transport(path)
    assert(result.error, path)
  end
end)
test("network timeout returns once with an explicit failure", function()
  local c = config({ provider = { endpoint = server .. "/slow", timeout_ms = 50 } })
  local calls, result = 0, nil
  provider.request({ model = "fixture", stream = true }, c, {
    delta = function() end,
    done = function(value)
      result = value
      calls = calls + 1
    end,
  })
  await(function()
    return calls > 0
  end)
  assert(result.error:find("timed out", 1, true))
  vim.wait(100)
  eq(calls, 1)
end)
test("default consent previews exact payload and sends nothing until y", function()
  setup()
  local buf = edit()
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local count = #stats()
  local preview = request()
  eq(#stats(), count)
  eq(vim.bo[preview.buf].modifiable, false)
  local lines = vim.api.nvim_buf_get_lines(preview.buf, 0, -1, false)
  local payload = vim.json.decode(lines[#lines])
  eq(payload.store, false)
  eq(payload.stream, true)
  assert(payload.instructions:find("UNTRUSTED", 1, true))
  key("y")
  await(function()
    return mentor._state.last and mentor._state.last.text ~= nil
  end)
  eq(#stats(), count + 1)
  eq(stats()[#stats()].body, payload)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before)
  eq(vim.bo[buf].modified, false)
end)
test("identical requests use bounded in-memory cache without another API call", function()
  local before = #stats()
  local buf = mentor._state.last.buf
  ui.close()
  vim.api.nvim_set_current_buf(buf)
  mentor.request("hint")
  await(function()
    return ui.current ~= nil
  end)
  assert(vim.api.nvim_win_get_config(ui.current.win).title[1][1]:find("кеш", 1, true))
  eq(#stats(), before)
end)
test("closing preview cancels without a cloud call", function()
  setup()
  edit()
  local count = #stats()
  request({ question = "cancel this preview" })
  key("q")
  eq(mentor.status().active, false)
  eq(#stats(), count)
end)
test("changed source invalidates an approved snapshot before send", function()
  setup()
  local buf = edit()
  local count = #stats()
  request({ question = "stale" })
  vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "  return xs[1] / #xs -- changed" })
  key("y")
  vim.wait(150)
  eq(#stats(), count)
  vim.bo[buf].modified = false
  ui.close()
  vim.api.nvim_set_current_buf(buf)
  vim.cmd.edit({ bang = true })
end)
test("changed ignore policy is checked again immediately before sharing", function()
  setup()
  edit()
  local count = #stats()
  request({ question = "policy change" })
  vim.fn.writefile({ "blocked.lua", "main.lua" }, fixture .. "/.mentorignore")
  key("y")
  vim.wait(150)
  eq(#stats(), count)
  vim.fn.writefile({ "blocked.lua", "private/" }, fixture .. "/.mentorignore")
end)
test("manual cancellation ignores late chunks and never caches partial output", function()
  setup({ provider = { endpoint = server .. "/slow" } })
  edit()
  request({ question = "slow cancellation" })
  key("y")
  await(function()
    return mentor._state.active and mentor._state.active.job
  end)
  mentor.cancel(true)
  local cached = vim.tbl_count(mentor._state.cache)
  vim.wait(500)
  eq(vim.tbl_count(mentor._state.cache), cached)
  eq(mentor.status().active, false)
end)
test("active observer shows local diagnostics without network, focus or insert disruption", function()
  setup({ mode = "active" })
  local buf = edit()
  local win = vim.api.nvim_get_current_win()
  local count = #stats()
  local ns = vim.api.nvim_create_namespace("observer-fixture")
  vim.diagnostic.set(ns, buf, { { lnum = 2, col = 0, severity = 1, message = "fixture problem" } })
  vim.api.nvim_exec_autocmds("DiagnosticChanged", { buffer = buf })
  await(function()
    return #vim.api.nvim_buf_get_extmarks(buf, require("mentor.observer").ns, 0, -1, {}) > 0
  end)
  eq(vim.api.nvim_get_current_win(), win)
  eq(ui.current, nil)
  eq(#stats(), count)
  mentor.set_mode("silent")
  eq(#vim.api.nvim_buf_get_extmarks(buf, require("mentor.observer").ns, 0, -1, {}), 0)
  vim.diagnostic.reset(ns)
end)
test("status, recap and multiline diagnostic windows remain readable and do not send data", function()
  setup()
  local buf = edit()
  local before = #stats()
  for _, action in ipairs({ "status", "recap", "local" }) do
    mentor.command({ fargs = { action } })
    assert(ui.current)
    eq(vim.bo[ui.current.buf].modifiable, false)
    ui.close()
  end
  eq(vim.api.nvim_get_current_buf(), buf)
  eq(#stats(), before)
end)
test("utility windows keep their originating buffer when switching projects", function()
  setup()
  edit()
  mentor._state.last = { buf = vim.api.nvim_get_current_buf() }
  vim.cmd.edit(vim.fn.fnameescape(fixture .. "/nested/main.lua"))
  local buf = vim.api.nvim_get_current_buf()
  mentor.command({ fargs = { "status" } })
  eq(ui.current.source_buf, buf)
  mentor.request("hint", { range = { 1, 1 }, question = "new buffer" })
  await(function()
    return ui.current ~= nil
  end)
  eq(mentor._state.last.buf, buf)
  key("q")
end)
test("explicit learning notes have private permissions and export refuses overwrite", function()
  local c = setup()
  eq(vim.uv.fs_stat(c.memory.dir), nil)
  assert(memory.remember(c, fixture, "project", "Check empty input before dividing."))
  eq(#memory.read(c, fixture, "project").notes, 1)
  eq(#memory.read(c, fixture, "developer").notes, 0)
  assert(memory.edit(c, fixture, "project", 1, "Check the empty collection contract."))
  eq(memory.read(c, fixture, "project").notes[1].text, "Check the empty collection contract.")
  eq(vim.uv.fs_stat(c.memory.dir).mode % 512, 448)
  local path = work .. "/export.json"
  assert(memory.export(c, fixture, "project", path))
  eq(vim.uv.fs_stat(path).mode % 512, 384)
  eq(memory.export(c, fixture, "project", path), false)
  assert(memory.forget(c, fixture, "project", "1"))
  eq(#memory.read(c, fixture, "project").notes, 0)
end)
test("expert routing and patch depth are explicit in the approved request", function()
  setup()
  edit()
  request({ expert = true, level = "patch", question = "explicit patch request" })
  local preview = vim.api.nvim_buf_get_lines(ui.current.buf, 0, -1, false)
  local payload = vim.json.decode(preview[#preview])
  eq(payload.model, mentor._state.config.provider.expert_model)
  assert(payload.instructions:find("explicitly requested a proposed patch", 1, true))
  key("q")
end)
test("opt-in session consent remains scoped to the project and endpoint", function()
  local c = setup({ privacy = { consent = "session" } })
  local buf = edit()
  request({ question = "session one" })
  key("y")
  await(function()
    return mentor._state.last.text ~= nil
  end)
  local count = #stats()
  mentor.request("hint", { buf = buf, question = "session two" })
  await(function()
    return mentor._state.last
      and mentor._state.last.opts.question == "session two"
      and mentor._state.last.text ~= nil
  end)
  eq(#stats(), count + 1)
  c.provider.endpoint = server .. "/other"
  mentor.request("hint", { buf = buf, question = "different endpoint" })
  await(function()
    return ui.current ~= nil
  end)
  eq(#stats(), count + 1)
  key("q")
  c.provider.endpoint = server .. "/responses"
  local other = work .. "/other-project"
  vim.fn.mkdir(other, "p")
  vim.system({ "git", "init", "-q", other }):wait()
  vim.fn.writefile({ "return 1" }, other .. "/main.lua")
  vim.cmd.edit(other .. "/main.lua")
  mentor.request("hint", { range = { 1, 1 }, question = "different project" })
  await(function()
    return ui.current ~= nil
  end)
  eq(#stats(), count + 1)
  key("q")
end)
test("related disk changes during a stream prevent caching the stale answer", function()
  local c = setup({ provider = { endpoint = server .. "/slow" } })
  edit()
  local original = assert(util.read(fixture .. "/helper.lua", 4096))
  mentor.command({ fargs = { "include", "helper.lua" } })
  await(function()
    return #(mentor._state.includes[fixture] or {}) == 1
  end)
  request({ question = "related file becomes stale" })
  key("y")
  await(function()
    return mentor._state.active and mentor._state.active.job
  end)
  vim.fn.writefile({ "return 'changed during request'" }, fixture .. "/helper.lua")
  await(function()
    return not mentor.status().active
  end)
  vim.fn.writefile(vim.split(original, "\n", { plain = true }), fixture .. "/helper.lua")
  eq(vim.tbl_count(mentor._state.cache), 0)
  eq(mentor._state.last.text, nil)
end)
test("source edit events cancel an in-flight request without accepting late output", function()
  setup({ provider = { endpoint = server .. "/slow" } })
  local buf = edit()
  request({ question = "automatic cancellation" })
  key("y")
  await(function()
    return mentor._state.active and mentor._state.active.job
  end)
  vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "  return 0 -- edited" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  eq(mentor.status().active, false)
  vim.wait(100)
  eq(vim.tbl_count(mentor._state.cache), 0)
  ui.close()
  vim.api.nvim_set_current_buf(buf)
  vim.cmd.edit({ bang = true })
end)
test("chat applies per-action preferences and carries only eligible prior turns", function()
  setup({
    language = "English",
    prompts = {
      global = "Use concise bullet points.",
      actions = { ["function-review"] = "Focus on numeric edge cases." },
    },
  })
  local buf = edit()
  local win = vim.api.nvim_get_current_win()
  local count = #stats()
  assert(mentor.request("function-review"))
  local session = chat.visible()
  assert(session and session.anchor.buf == buf)
  eq(vim.api.nvim_get_current_win(), win)
  await(function()
    return ui.current ~= nil
  end)
  local first = vim.api.nvim_buf_get_lines(ui.current.buf, -2, -1, false)[1]
  local payload = vim.json.decode(first)
  assert(payload.instructions:find("English", 1, true))
  assert(payload.instructions:find("Use concise bullet points.", 1, true))
  assert(payload.instructions:find("Focus on numeric edge cases.", 1, true))
  eq(vim.json.decode(payload.input).recent_dialogue, nil)
  eq(#stats(), count)
  key("y")
  await(function()
    return session.turns[1].complete
  end)
  eq(vim.api.nvim_get_current_win(), win)
  eq(#stats(), count + 1)
  chat.hide()
  edit("helper.lua")
  assert(mentor.request("discuss", { question = "Which case should I check first?" }))
  eq(chat.visible(), session)
  await(function()
    return ui.current ~= nil
  end)
  local next_body = vim.json.decode(vim.api.nvim_buf_get_lines(ui.current.buf, -2, -1, false)[1])
  local input = vim.json.decode(next_body.input)
  eq(input.context.file, "helper.lua")
  eq(#input.recent_dialogue, 1)
  eq(input.recent_dialogue[1].question, session.turns[1].question)
  assert(not next_body.instructions:find("Focus on numeric edge cases.", 1, true))
  key("y")
  await(function()
    return session.turns[2].complete
  end)
  assert(mentor.request("tests"))
  await(function()
    return ui.current ~= nil
  end)
  vim.fn.writefile({ "blocked.lua", "main.lua" }, fixture .. "/.mentorignore")
  key("y")
  await(function()
    return not mentor.status().active
  end)
  eq(#stats(), count + 2)
  assert(mentor.request("discuss", { question = "What contract is visible here?" }))
  await(function()
    return ui.current ~= nil
  end)
  local clean = vim.json.decode(vim.api.nvim_buf_get_lines(ui.current.buf, -2, -1, false)[1])
  eq(vim.json.decode(clean.input).recent_dialogue, nil)
  key("q")
  vim.fn.writefile({ "blocked.lua", "private/" }, fixture .. "/.mentorignore")
  vim.cmd("Mentor new")
  vim.cmd("stopinsert")
  eq(#session.turns, 0)
  chat.hide()
end)

test("a fresh tab can start a code-free conversation without previous turns", function()
  setup()
  vim.cmd("tabnew")
  assert(mentor.request("discuss", { question = "What is a closure?" }))
  await(function()
    return ui.current ~= nil
  end)
  local payload = vim.json.decode(vim.api.nvim_buf_get_lines(ui.current.buf, -2, -1, false)[1])
  local input = vim.json.decode(payload.input)
  eq(input.context.code, "")
  eq(input.recent_dialogue, nil)
  key("q")
  vim.cmd("tabclose")
end)

test("insertion uses the outermost declaration or the current top-level blank line", function()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "lua"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "local function outer()",
    "  local function inner()",
    "    return 1",
    "  end",
    "  return inner()",
    "end",
    "",
    "return outer",
  })
  eq(insert.plan(buf, 3), 6)
  eq(insert.plan(buf, 7), 6)
  eq(insert.plan(buf, 8), 7)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local function broken(", "" })
  eq(insert.plan(buf, 2), nil)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("only one complete fenced code snippet can be inserted", function()
  local fence = string.rep(string.char(96), 3)
  local snippet = fence .. "lua\nlocal n = 1\n" .. fence
  eq(insert.extract("Explanation\n\n" .. snippet), { "local n = 1" })
  eq(insert.extract(snippet .. "\n\n" .. snippet), nil)
  eq(insert.extract(fence .. "lua\nlocal n = 1"), nil)
  eq(insert.extract(fence .. "diff\n+local n = 1\n" .. fence), nil)
end)

test("a write proposal sees file context and rejects edits made after its insertion preview", function()
  setup()
  local buf = edit()
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert(mentor.request("write", { question = "Write a Fibonacci function." }))
  await(function()
    return ui.current ~= nil
  end)
  local payload = vim.json.decode(vim.api.nvim_buf_get_lines(ui.current.buf, -2, -1, false)[1])
  local source = vim.json.decode(payload.input).context
  eq(source.first, 1)
  eq(source.last, #before)
  eq(source.insertion.after_line, 4)
  key("y")
  local turn = chat.visible().turns[1]
  await(function()
    return turn.complete
  end)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before)
  mentor.command({ fargs = { "insert" } })
  assert(ui.current)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before)
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "-- edited after preview" })
  key("y")
  eq(turn.inserted, nil)
  eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false), { "-- edited after preview" })
  assert(not table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("fibonacci", 1, true))
  vim.bo[buf].modified = false
  vim.cmd.edit({ bang = true })
end)

test("session ceilings include cancellations and cannot be reset by clear", function()
  local count = mentor.status().requests
  setup({ limits = { requests_per_session = math.max(1, count) } })
  edit()
  local before = #stats()
  request({ question = "over limit" })
  key("y")
  vim.wait(150)
  eq(#stats(), before)
  mentor.command({ fargs = { "clear" } })
  eq(mentor.status().requests, count)
end)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
else
  vim.cmd("qa!")
end
