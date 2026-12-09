-- Add this specification to your lazy.nvim plugin directory.
return {
  name = "nvim-mentor-ai",
  dir = vim.fn.expand("~/Workspace/tools/nvim-mentor-ai"),
  cmd = "Mentor",
  main = "mentor",
  opts = {
    mode = "silent",
    language = "Українська",
    provider = {
      -- Prefer an exported OPENAI_API_KEY, or explicitly select a trusted file:
      env_file = vim.fn.expand("~/Workspace/tools/nvim-mentor-ai/.env"),
      model = "gpt-4.1-mini",
      expert_model = "gpt-4.1",
      max_output_tokens = 1000,
    },
    privacy = { consent = "always" },
  },
}
