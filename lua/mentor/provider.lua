local security = require("mentor.security")
local util = require("mentor.util")
local M = {}

-- Incremental SSE parser: transport chunks may split UTF-8, JSON and event boundaries.
function M.parser(api, on_delta)
  local p = { pending = "", data = {}, text = "", completed = false, usage = {}, error = nil, received = 0 }
  local function append(delta)
    if type(delta) ~= "string" then
      return
    end
    p.text = p.text .. delta
    on_delta(delta)
  end
  local function event()
    if #p.data == 0 then
      return
    end
    local raw = table.concat(p.data, "\n")
    p.data = {}
    if raw == "[DONE]" then
      p.completed = true
      return
    end
    local ok, value = pcall(vim.json.decode, raw)
    if not ok or type(value) ~= "table" then
      p.error = "malformed streaming event"
      return
    end
    if value.error or value.type == "error" or value.type == "response.failed" then
      p.error = "provider reported a failed request"
    elseif api == "chat" then
      if value.choices ~= nil and type(value.choices) ~= "table" then
        p.error = "malformed chat event"
        return
      end
      for _, choice in ipairs(value.choices or {}) do
        if type(choice) ~= "table" then
          p.error = "malformed chat choice"
          return
        end
        if type(choice.delta) == "table" then
          append(choice.delta.content)
        end
        if choice.finish_reason == "length" then
          p.error = "output token limit reached; request a shorter explanation"
        end
        if choice.finish_reason == "content_filter" then
          p.error = "provider filtered the response"
        end
      end
      if type(value.usage) == "table" then
        p.usage = value.usage
      end
    elseif value.type == "response.output_text.delta" or value.type == "response.refusal.delta" then
      append(value.delta)
    elseif value.type == "response.completed" then
      p.completed = true
      if type(value.response) == "table" then
        p.usage = type(value.response.usage) == "table" and value.response.usage or {}
        if p.text == "" then
          local output = type(value.response.output) == "table" and value.response.output or {}
          for _, item in ipairs(output) do
            local content = type(item) == "table" and type(item.content) == "table" and item.content or {}
            for _, part in ipairs(content) do
              if type(part) == "table" then
                append(part.text or part.refusal)
              end
            end
          end
        end
      end
    elseif value.type == "response.incomplete" then
      p.error = "response incomplete (output limit or provider interruption)"
    end
  end
  function p.feed(chunk)
    p.received = p.received + #chunk
    if p.received > 2097152 then
      p.error = "provider response exceeds safety limit"
      return
    end
    p.pending = p.pending .. chunk
    while true do
      local ending = p.pending:find("\n", 1, true)
      if not ending then
        break
      end
      local line = p.pending:sub(1, ending - 1):gsub("\r$", "")
      p.pending = p.pending:sub(ending + 1)
      if line == "" then
        event()
      elseif line:sub(1, 5) == "data:" then
        p.data[#p.data + 1] = line:sub(6):gsub("^ ", "")
      elseif line:match("^MENTOR_HTTP_STATUS:%d+$") then
        p.http_status = tonumber(line:match("%d+"))
      end
    end
  end
  function p.finish()
    if p.pending ~= "" then
      p.feed("\n")
    end
    event()
  end
  return p
end

local function quote(value)
  return '"'
    .. value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
    .. '"'
end

function M.request(payload, config, callbacks)
  local endpoint, endpoint_err = security.endpoint(config)
  local key, key_err = security.key(config)
  if not endpoint or not key then
    vim.schedule(function()
      callbacks.done({ error = endpoint_err or key_err })
    end)
    return { cancel = function() end }
  end
  local finished, job = false, nil
  local parser = M.parser(config.provider.api, function(delta)
    if not finished then
      callbacks.delta(util.safe_text(delta))
    end
  end)
  local function finish(result)
    if finished then
      return
    end
    finished = true
    callbacks.done(result)
  end
  local stdin = {
    "url = " .. quote(endpoint),
    'request = "POST"',
    'header = "Content-Type: application/json"',
    'header = "Accept: text/event-stream"',
    "data = " .. quote(vim.json.encode(payload)),
  }
  if key ~= "" then
    stdin[#stdin + 1] = "header = " .. quote("Authorization: Bearer " .. key)
  end
  local command = {
    "curl",
    "-q",
    "--config",
    "-",
    "--silent",
    "--show-error",
    "--no-buffer",
    "--fail-with-body",
    "--proto",
    "=https,http",
    "--max-time",
    tostring(config.provider.timeout_ms / 1000),
    "--connect-timeout",
    tostring(config.provider.connect_timeout_ms / 1000),
    "--write-out",
    "\nMENTOR_HTTP_STATUS:%{http_code}\n",
  }
  local ok, result = pcall(
    vim.system,
    command,
    {
      stdin = table.concat(stdin, "\n") .. "\n",
      text = true,
      timeout = config.provider.timeout_ms + 1000,
      stdout = util.schedule(function(err, chunk)
        if finished then
          return
        end
        if err then
          parser.error = "could not read provider stream"
        end
        if chunk then
          parser.feed(chunk)
        end
        if parser.error then
          if job then
            job:kill(15)
          end
          finish({ error = parser.error, text = util.safe_text(parser.text), usage = parser.usage })
        end
      end),
      stderr = function() end, -- curl errors can contain remote text; report static, actionable errors below
    },
    util.schedule(function(exit)
      if finished then
        return
      end
      parser.finish()
      local err = parser.error
      if exit.code ~= 0 then
        local status = parser.http_status
        local messages = {
          [401] = "API authentication failed; check the configured key",
          [403] = "provider denied access to this model or project",
          [404] = "model or endpoint not found; check provider settings",
          [429] = "provider rate or credit limit reached; no automatic retry",
        }
        if status and status >= 400 then
          err = messages[status] or ("provider HTTP " .. status)
        elseif exit.code == 28 or exit.code == 124 then
          err = "request timed out; try a smaller context"
        else
          err = "connection failed (curl exit " .. tostring(exit.code) .. "); check endpoint and network"
        end
      elseif not parser.completed then
        err = err or "stream ended without completion; partial response is unverified"
      elseif parser.text == "" then
        err = err or "provider returned no text"
      end
      finish({ text = util.safe_text(parser.text), usage = parser.usage, error = err, model = payload.model })
    end)
  )
  if ok then
    job = result
  else
    vim.schedule(function()
      finish({ error = "could not start curl; install curl and run :checkhealth mentor" })
    end)
  end
  return {
    cancel = function()
      if finished then
        return
      end
      if job then
        job:kill(15)
      end
      finish({ error = "cancelled", cancelled = true, text = util.safe_text(parser.text) })
    end,
  }
end

return M
