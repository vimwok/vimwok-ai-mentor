local util = require("mentor.util")
local M = { current = nil }

function M.close()
  local current = M.current
  M.current = nil
  if not current then
    return
  end
  if vim.api.nvim_win_is_valid(current.win) then
    vim.api.nvim_win_close(current.win, true)
  end
  if current.on_close then
    current.on_close()
  end
end

function M.open(title, lines, config, opts)
  opts = opts or {}
  local current_buf = vim.api.nvim_get_current_buf()
  local source_buf = opts.source_buf
    or (M.current and M.current.buf == current_buf and M.current.source_buf)
    or current_buf
  M.close()
  local origin = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undolevels = -1
  vim.bo[buf].modeline = false
  vim.bo[buf].filetype = opts.filetype or "markdown"
  local function geometry()
    local lines = vim.o.lines - vim.o.cmdheight
    local width = math.max(1, math.min(config.ui.width, vim.o.columns - 4))
    local height = math.max(1, math.min(config.ui.height, lines - 4))
    return {
      relative = "editor",
      width = width,
      height = height,
      row = math.max(0, math.floor((lines - height - 2) / 2)),
      col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    }
  end
  local win = vim.api.nvim_open_win(
    buf,
    true,
    vim.tbl_extend("force", geometry(), {
      style = "minimal",
      border = config.ui.border,
      title = " " .. title .. " ",
      title_pos = "center",
      footer = opts.footer or " q close · <CR> source ",
      footer_pos = "center",
      noautocmd = true,
    })
  )
  local resize = vim.api.nvim_create_autocmd("VimResized", {
    callback = function()
      vim.api.nvim_win_set_config(win, geometry())
    end,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].conceallevel = 0
  vim.wo[win].winfixbuf = true
  local handle = { buf = buf, win = win, origin = origin, source_buf = source_buf, on_close = opts.on_close }
  M.current = handle
  function handle.set(content)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local lines = {}
    for _, line in ipairs(content) do
      vim.list_extend(lines, vim.split(util.safe_text(line), "\n", { plain = true }))
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
  end
  function handle.title(value)
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, { title = " " .. value .. " " })
    end
  end
  handle.set(lines)
  local mappings = vim.tbl_extend("force", { q = M.close, ["<Esc>"] = M.close }, opts.keys or {})
  for key, fn in pairs(mappings) do
    vim.keymap.set("n", key, fn, { buffer = buf, silent = true, nowait = true })
  end
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.api.nvim_del_autocmd(resize)
      if M.current == handle then
        M.current = nil
        if handle.on_close then
          handle.on_close()
        end
      end
    end,
  })
  return handle
end

function M.preview(snapshot, payload, config, send, opts)
  opts = opts or {}
  local encoded = vim.json.encode(payload)
  local content = {
    "# Перевірте вміст перед відправленням",
    "",
    "Адреса: " .. config.provider.endpoint,
    "Модель: "
      .. payload.model
      .. " · ліміт відповіді: "
      .. config.provider.max_output_tokens
      .. " токенів",
    snapshot.context.file ~= "" and ("Файл: %s:%d-%d"):format(
      snapshot.context.file,
      snapshot.context.first,
      snapshot.context.last
    ) or "Без коду",
    "Контекст: "
      .. snapshot.bytes
      .. " байтів · редагувань секретів: "
      .. snapshot.redactions,
    "Натисніть y, щоб надіслати саме цей знімок. q / Esc - скасувати.",
    "Це передавання коду зовнішньому сервісу. Перевірте текст нижче; пошук секретів не дає повної гарантії.",
    "",
  }
  if snapshot.context.target then
    local target = snapshot.context.target
    local label = target.kind == "function" and "Функція" or "Символ"
    vim.list_extend(content, { label .. " · " .. (target.name or "ім’я не визначено"), "" })
  end
  if snapshot.context.insertion then
    local after = snapshot.context.insertion.after_line
    local location = after > 0 and ("після L%d"):format(after) or "на початку файла"
    vim.list_extend(content, { "Місце вставлення · " .. location, "" })
  end
  if snapshot.context.code ~= "" then
    vim.list_extend(content, { "## Код, який буде надіслано", "" })
    vim.list_extend(content, vim.split(snapshot.context.code, "\n", { plain = true }))
  end
  if snapshot.context.imports and snapshot.context.imports ~= "" then
    vim.list_extend(content, { "", "## Імпорти", "" })
    vim.list_extend(content, vim.split(snapshot.context.imports, "\n", { plain = true }))
  end
  for _, diagnostic in ipairs(snapshot.context.diagnostics) do
    content[#content + 1] =
      string.format("L%d · %s: %s", diagnostic.line, diagnostic.source, diagnostic.message)
  end
  for _, related in ipairs(snapshot.context.related) do
    local label = ({
      ["LSP reference"] = "Посилання LSP",
      ["LSP definition under cursor"] = "Визначення LSP",
    })[related.origin] or "Доданий файл"
    vim.list_extend(
      content,
      { "", ("## %s · %s:%d"):format(label, related.file, related.line or related.first), "" }
    )
    vim.list_extend(content, vim.split(related.code, "\n", { plain = true }))
  end
  if snapshot.context.diff and snapshot.context.diff ~= "" then
    vim.list_extend(content, { "", "## Git diff (з диска)", "" })
    vim.list_extend(content, vim.split(snapshot.context.diff, "\n", { plain = true }))
  end
  vim.list_extend(content, { "", "## Інструкція моделі", "" })
  local instructions = payload.instructions or payload.messages[1].content
  vim.list_extend(content, vim.split(instructions, "\n", { plain = true }))
  local input = payload.input or payload.messages[2].content
  local dialogue = vim.json.decode(input).recent_dialogue
  if dialogue then
    vim.list_extend(
      content,
      { "", "## Попередні репліки, які буде надіслано" }
    )
    for _, turn in ipairs(dialogue) do
      vim.list_extend(content, { "", "Ви · " .. turn.question, "Ментор · " .. turn.answer })
    end
  end
  vim.list_extend(content, {
    "",
    "## Дані запиту (JSON)",
    "",
    input,
    "",
    "## Повний HTTP body (точні байти JSON)",
    "",
    encoded,
  })
  local handle
  handle = M.open("Mentor · дозвіл на запит", content, config, {
    source_buf = snapshot.buf,
    footer = " y send snapshot · q cancel ",
    on_close = opts.on_close,
    keys = {
      y = function()
        if M.current ~= handle then
          return
        end
        send()
      end,
    },
  })
  return handle
end

function M.result(snapshot, action, level, config, callbacks)
  local handle
  local body = ""
  local prefix = {
    "# " .. action .. " · " .. level,
    "",
    snapshot.context.file
      .. ":"
      .. snapshot.context.first
      .. "-"
      .. snapshot.context.last
      .. " · "
      .. snapshot.context.scope,
    "",
    "",
  }
  local pending, alive = false, true
  local function render()
    pending = false
    if not alive then
      return
    end
    local lines = vim.deepcopy(prefix)
    vim.list_extend(lines, vim.split(body, "\n", { plain = true }))
    handle.set(lines)
  end
  local keys = {}
  for key, target in pairs({ s = "socratic", h = "hint", e = "explain", x = "example", p = "patch" }) do
    keys[key] = function()
      if callbacks.level then
        callbacks.level(target)
      end
    end
  end
  keys["<CR>"] = function()
    if not vim.api.nvim_buf_is_valid(snapshot.buf) then
      return
    end
    local line = vim.api.nvim_get_current_line()
    local target = tonumber(line:match("L(%d+)")) or snapshot.context.first
    target = math.max(snapshot.context.first, math.min(snapshot.context.last, target))
    M.close()
    local source_win = vim.fn.bufwinid(snapshot.buf)
    if source_win >= 0 then
      vim.api.nvim_set_current_win(source_win)
    else
      vim.api.nvim_set_current_buf(snapshot.buf)
    end
    vim.api.nvim_win_set_cursor(0, { math.min(target, vim.api.nvim_buf_line_count(snapshot.buf)), 0 })
  end
  handle = M.open("Mentor · очікування...", prefix, config, {
    source_buf = snapshot.buf,
    footer = " s question · h hint · e explain · x example · p diff · q close ",
    keys = keys,
    on_close = function()
      alive = false
      if callbacks.close then
        callbacks.close()
      end
    end,
  })
  function handle.delta(delta)
    body = body .. delta
    if pending or not alive then
      return
    end
    pending = true
    vim.defer_fn(render, 40)
  end
  function handle.finish(text, status)
    body = text or body
    render()
    handle.title("Mentor · " .. status)
  end
  return handle
end

return M
