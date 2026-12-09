local util = require("mentor.util")
local M = { ns = vim.api.nvim_create_namespace("mentor-local-hints"), hints = {}, timer = nil }

function M.scan(buf, config)
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  M.hints[buf] = {}
  if config.mode ~= "active" then
    return
  end
  local size = vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf))
  if size > config.context.max_file_bytes then
    return
  end
  local seen = {}
  for _, d in ipairs(vim.diagnostic.get(buf, { severity = { min = config.observer.severity } })) do
    local identity = tostring(d.lnum) .. ":" .. d.message
    if d.namespace ~= M.ns and not seen[identity] then
      seen[identity] = true
      M.hints[buf][#M.hints[buf] + 1] =
        { line = d.lnum + 1, message = d.message, source = d.source or "diagnostic" }
      if #M.hints[buf] >= config.observer.max_hints then
        break
      end
    end
  end
  for _, hint in ipairs(M.hints[buf]) do
    if hint.line <= vim.api.nvim_buf_line_count(buf) then
      vim.api.nvim_buf_set_extmark(buf, M.ns, hint.line - 1, 0, {
        virt_text = { { "  ◇ Mentor · :Mentor local", "DiagnosticHint" } },
        virt_text_pos = "eol",
        priority = 40,
      })
    end
  end
end

function M.setup(config)
  M.stop()
  local group = vim.api.nvim_create_augroup("MentorObserver", { clear = true })
  vim.api.nvim_create_autocmd({ "DiagnosticChanged", "BufEnter", "InsertLeave", "BufWritePost" }, {
    group = group,
    callback = function(event)
      if M.timer then
        M.timer:stop()
        M.timer:close()
      end
      M.timer = vim.uv.new_timer()
      local timer = M.timer
      timer:start(
        config.observer.debounce_ms,
        0,
        util.schedule(function()
          if M.timer ~= timer then
            return
          end
          timer:close()
          M.timer = nil
          if vim.fn.mode():sub(1, 1) ~= "i" then
            M.scan(event.buf, config)
          end
        end)
      )
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(event)
      M.hints[event.buf] = nil
    end,
  })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      M.scan(buf, config)
    end
  end
end

function M.stop()
  if M.timer then
    M.timer:stop()
    M.timer:close()
    M.timer = nil
  end
  pcall(vim.api.nvim_del_augroup_by_name, "MentorObserver")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    end
  end
  M.hints = {}
end

return M
