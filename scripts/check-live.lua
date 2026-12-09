-- Explicit opt-in only. Sends a synthetic five-line Lua fixture, never a project buffer.
assert(vim.env.MENTOR_LIVE == "1", "Set MENTOR_LIVE=1 to authorize two small OpenAI requests")
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local key_file = arg[1] or (root .. "/.env")
local work = vim.fn.tempname()
vim.fn.mkdir(work, "p", 448)
local file = work .. "/average.lua"
local source = {
  "local function average(values)",
  "  local total = 0",
  "  for _, value in ipairs(values) do total = total + value end",
  "  return total / #values",
  "end",
}
vim.fn.writefile(source, file)
vim.cmd.edit(vim.fn.fnameescape(file))
vim.bo.filetype = "lua"
vim.o.columns, vim.o.lines = 120, 40
vim.api.nvim_win_set_cursor(0, { 4, 2 })
local mentor = require("mentor")
local ui = require("mentor.ui")
mentor.setup({
  provider = { env_file = key_file, timeout_ms = 45000 },
  limits = { cooldown_ms = 1, requests_per_session = 2 },
})
local buf = vim.api.nvim_get_current_buf()
local report = { checks = {}, model = mentor.status().model, source = "synthetic Lua fixture only" }
for _, level in ipairs({ "socratic", "explain" }) do
  local started = vim.uv.hrtime()
  mentor.request("review", { buf = buf, level = level, range = { 1, 5 }, cursor = 4 })
  assert(
    vim.wait(5000, function()
      return ui.current ~= nil
    end, 10),
    "consent preview did not open"
  )
  local preview = vim.api.nvim_buf_get_lines(ui.current.buf, 0, -1, false)
  local payload = vim.json.decode(preview[#preview])
  assert(payload.store == false and payload.model == report.model)
  assert(payload.input:find("average", 1, true))
  vim.fn.maparg("y", "n", false, true).callback()
  assert(
    vim.wait(50000, function()
      return not mentor.status().active
    end, 20),
    "live request timed out"
  )
  local answer = mentor._state.last.text
  if not answer then
    local lines = ui.current and vim.api.nvim_buf_get_lines(ui.current.buf, 0, -1, false) or {}
    error("Live request failed: " .. table.concat(lines, "\n"))
  end
  assert(answer:match("L%d+"), "answer must cite a source line")
  assert(vim.fn.match(answer, "[А-Яа-яІіЇїЄєҐґ]") >= 0, "answer must contain Ukrainian text")
  if level == "socratic" then
    assert(answer:find("?", 1, true), "socratic response must be a question")
    assert(not answer:find("```", 1, true), "socratic response must not generate code")
  end
  assert(vim.deep_equal(source, vim.api.nvim_buf_get_lines(buf, 0, -1, false)), "source buffer changed")
  assert(not vim.bo[buf].modified, "source was marked modified")
  report.checks[#report.checks + 1] = {
    level = level,
    passed = true,
    bytes = #answer,
    latency_ms = math.floor((vim.uv.hrtime() - started) / 1000000),
  }
  print(
    "PASS live OpenAI "
      .. level
      .. ": line references, Ukrainian response, source untouched ("
      .. #answer
      .. " bytes)"
  )
  ui.close()
end
report.passed = true
report.usage = mentor.status()
vim.fn.mkdir(root .. "/dev", "p")
vim.fn.writefile({ vim.json.encode(report) }, root .. "/dev/live-check.json")
vim.fn.delete(work, "rf")
vim.cmd("qa!")
