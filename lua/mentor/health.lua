local M = {}
function M.check()
  local health = vim.health
  health.start("Mentor · requirements and privacy")
  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim >= 0.10")
  else
    health.error("Neovim >= 0.10 required")
  end
  for _, tool in ipairs({ "curl", "git" }) do
    if vim.fn.executable(tool) == 1 then
      health.ok(tool .. " available")
    else
      health.error("Install " .. tool)
    end
  end
  local config = require("mentor")._state.config or require("mentor.config").resolve({})
  local endpoint, endpoint_err = require("mentor.security").endpoint(config)
  if endpoint then
    health.ok("Endpoint: " .. endpoint)
  else
    health.error(endpoint_err)
  end
  local key, key_err = require("mentor.security").key(config)
  if key then
    health.ok("API credential configured (value hidden)")
  else
    health.warn(key_err)
  end
  health.info(
    "Mode: " .. config.mode .. "; consent: " .. config.privacy.consent .. "; automatic cloud calls: disabled"
  )
  health.info(
    "No code edits, tool execution, response logs or automatic memory writes. Git metadata is read only on explicit requests."
  )
  if not config.privacy.redact_secrets then
    health.warn("Secret redaction disabled by user configuration")
  end
end
return M
