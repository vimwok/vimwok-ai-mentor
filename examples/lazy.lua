-- Add this specification to your lazy.nvim plugin directory.
return {
  name = "vimwok-ai-mentor",
  dir = vim.fn.expand("~/vimwok-ai-mentor"),
  cmd = "Mentor",
  main = "mentor",
  opts = {
    mode = "silent",
    language = "Українська",
    provider = {
      -- Prefer an exported OPENAI_API_KEY, or explicitly select a trusted file:
      env_file = vim.fn.expand("~/vimwok-ai-mentor/.env"),
      model = "gpt-4.1-mini",
      expert_model = "gpt-4.1",
      max_output_tokens = 1000,
    },
    privacy = { consent = "always" },
  },
}
