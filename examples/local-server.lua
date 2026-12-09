-- A trusted OpenAI-compatible local server. No key is required in this example.
require("mentor").setup({
  provider = {
    api = "chat",
    endpoint = "http://127.0.0.1:1234/v1/chat/completions",
    model = "your-local-model",
    expert_model = "your-local-model",
    require_api_key = false,
    allow_insecure_localhost = true,
  },
  privacy = { consent = "always" },
})
