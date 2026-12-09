local M = {}

M.defaults = {
  mode = "silent", -- silent | active | pair; automatic cloud calls are never made
  language = "Українська",
  prompts = { global = "", actions = {} },
  chat = { history_turns = 6, history_bytes = 12000 },
  level = "socratic", -- socratic | hint | explain | example | patch
  provider = {
    api = "responses", -- responses | chat (OpenAI-compatible servers)
    endpoint = "https://api.openai.com/v1/responses",
    api_key_env = "OPENAI_API_KEY",
    env_file = nil, -- absolute path; never discovered from the current project
    model = "gpt-4.1-mini",
    expert_model = "gpt-4.1",
    timeout_ms = 45000,
    connect_timeout_ms = 10000,
    max_output_tokens = 1000,
    allow_insecure_localhost = false,
    require_api_key = true,
  },
  privacy = {
    consent = "always", -- always | session (explicit opt-in, scoped to project AND endpoint)
    redact_secrets = true,
    ignore = { "*.min.*", "*.lock", "node_modules/**", "vendor/**", "dist/**", "build/**" },
  },
  context = {
    max_bytes = 24000,
    max_question_bytes = 2000,
    max_lines = 220,
    fallback_lines = 50,
    max_file_bytes = 512000,
    max_diagnostics = 12,
    imports = true,
    git_diff = false, -- only the current file; unstaged changes, explicitly opt in
    lsp = true,
    lsp_timeout_ms = 700,
    include_definition = false, -- definition under cursor, within project only
    max_related = 3,
    max_references = 6,
    related_lines = 60,
  },
  observer = { debounce_ms = 800, max_hints = 3, severity = vim.diagnostic.severity.WARN },
  limits = {
    requests_per_session = 30,
    output_tokens_per_session = 30000, -- reserved upper bounds; failed/cancelled calls still count
    cooldown_ms = 1500,
    cache_entries = 12,
    cache_ttl_s = 300,
  },
  ui = { width = 84, height = 28, border = "rounded", sidebar_width = 54 },
  memory = { dir = vim.fn.stdpath("state") .. "/mentor", max_notes = 100, max_note_bytes = 2000 },
}

local function one_of(value, choices, label)
  assert(vim.tbl_contains(choices, value), "mentor: invalid " .. label)
end

function M.resolve(opts)
  local c = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  one_of(c.mode, { "silent", "active", "pair" }, "mode")
  one_of(c.level, { "socratic", "hint", "explain", "example", "patch" }, "level")
  one_of(c.provider.api, { "responses", "chat" }, "provider.api")
  one_of(c.privacy.consent, { "always", "session" }, "privacy.consent")
  for _, group in ipairs({ "context", "limits", "observer", "ui", "memory", "provider", "chat" }) do
    for key, value in pairs(c[group]) do
      if type(M.defaults[group][key]) == "number" then
        assert(
          type(value) == "number" and value > 0 and value % 1 == 0,
          "mentor: invalid " .. group .. "." .. key
        )
      end
    end
  end
  assert(c.context.max_bytes >= 1024, "mentor: context.max_bytes must be at least 1024")
  assert(c.context.max_lines >= 5, "mentor: context.max_lines must be at least 5")
  for _, group in ipairs({ "provider", "privacy", "context" }) do
    for key, default in pairs(M.defaults[group]) do
      if type(default) == "boolean" then
        assert(type(c[group][key]) == "boolean", "mentor: invalid " .. group .. "." .. key)
      elseif type(default) == "string" then
        assert(
          type(c[group][key]) == "string" and c[group][key] ~= "",
          "mentor: invalid " .. group .. "." .. key
        )
      end
    end
  end
  assert(type(c.language) == "string" and #c.language > 0, "mentor: invalid language")
  assert(type(c.prompts) == "table" and type(c.prompts.global) == "string", "mentor: invalid prompts.global")
  assert(type(c.prompts.actions) == "table", "mentor: invalid prompts.actions")
  local chat_actions = require("mentor.actions")
  local prompt_actions = { hint = true, review = true, explain = true, risks = true, optimize = true }
  for _, action in pairs(chat_actions) do
    prompt_actions[action.command] = true
  end
  for name, prompt in pairs(c.prompts.actions) do
    assert(prompt_actions[name] and type(prompt) == "string", "mentor: invalid prompt for " .. tostring(name))
  end
  assert(type(c.privacy.ignore) == "table", "mentor: privacy.ignore must be a list")
  for _, pattern in ipairs(c.privacy.ignore) do
    assert(type(pattern) == "string", "mentor: privacy.ignore entries must be strings")
  end
  assert(c.provider.api_key_env:match("^[%a_][%w_]*$"), "mentor: invalid provider.api_key_env")
  assert(
    type(c.memory.dir) == "string" and c.memory.dir:sub(1, 1) == "/",
    "mentor: memory.dir must be absolute"
  )
  assert(c.observer.severity <= vim.diagnostic.severity.HINT, "mentor: invalid observer.severity")
  if c.provider.env_file ~= nil then
    assert(
      type(c.provider.env_file) == "string" and c.provider.env_file:sub(1, 1) == "/",
      "mentor: env_file must be absolute"
    )
  end
  return c
end

return M
