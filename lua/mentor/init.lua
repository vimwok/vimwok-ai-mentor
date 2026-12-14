local util = require("mentor.util")
local ui = require("mentor.ui")
local context = require("mentor.context")
local security = require("mentor.security")
local observer = require("mentor.observer")
local chat = require("mentor.chat")
local chat_actions = require("mentor.actions")
local M = { version = require("mentor.version") }
local state = {
  config = nil,
  active = nil,
  generation = 0,
  cache = {},
  cache_order = {},
  grants = {},
  includes = {},
  events = {},
  requests = 0,
  reserved_output_tokens = 0,
  actual_input_tokens = 0,
  actual_output_tokens = 0,
  last_started = nil,
  last = nil,
}
M._state = state

local actions = { "hint", "review", "explain", "risks", "optimize" }
local signals = {}
for name, action in pairs(chat_actions) do
  signals[action.command] = name
end
local levels = { "socratic", "hint", "explain", "example", "patch" }
local commands = {
  "hint",
  "review",
  "explain",
  "risks",
  "optimize",
  "discuss",
  "write",
  "insert",
  "chat",
  "toggle",
  "new",
  "function",
  "symbol",
  "function-review",
  "tests",
  "local",
  "preview",
  "open",
  "cancel",
  "mode",
  "level",
  "status",
  "recap",
  "include",
  "exclude",
  "memory",
  "remember",
  "forget",
  "export",
  "edit",
  "clear",
}

local function event(kind, data)
  data = data or {}
  data.kind, data.time = kind, os.date("!%H:%M:%S")
  state.events[#state.events + 1] = data
  if #state.events > 200 then
    table.remove(state.events, 1)
  end
end

local function ensure()
  if not state.config then
    M.setup({})
  end
  return state.config
end

local function current_source()
  local buf = vim.api.nvim_get_current_buf()
  if ui.current and ui.current.buf == buf and ui.current.source_buf then
    return ui.current.source_buf
  end
  local session = chat.current()
  if session and vim.api.nvim_buf_is_valid(session.anchor.buf) then
    return session.anchor.buf
  end
  return buf
end

local function anchor(opts)
  local session = chat.current()
  local buf = opts.buf or current_source()
  local win = vim.fn.bufwinid(buf)
  local pos = session and session.anchor.buf == buf and { session.anchor.cursor, session.anchor.column }
    or (win >= 0 and vim.api.nvim_win_get_cursor(win) or { 1, 0 })
  return { buf = buf, cursor = opts.cursor or pos[1], column = opts.column or pos[2] }
end

function M.cancel(quiet)
  state.generation = state.generation + 1
  local active = state.active
  state.active = nil
  if active and active.job then
    active.job.cancel()
  end
  if active and active.preview and active.preview == ui.current then
    ui.current.on_close = nil
    ui.close()
  end
  if active and active.view then
    active.view.finish(nil, "скасовано")
  end
  if active and not quiet then
    util.notify("запит скасовано")
  end
end

local function show_chat(session, config, focus, action)
  local shown, err = chat.show(session, config, function(conversation, question, requested_action)
    local opts = vim.tbl_extend("force", conversation.anchor, { question = question })
    return M.request(requested_action, opts)
  end, focus, action)
  if not shown then
    util.notify(err, vim.log.levels.WARN)
  end
  return shown
end

function M.chat(toggle, action)
  local config = ensure()
  if toggle and chat.hide() then
    return
  end
  local source = anchor({})
  local session = chat.session(vim.api.nvim_get_current_tabpage(), util.root(source.buf), source)
  show_chat(session, config, true, action)
end

function M.insert()
  local config = ensure()
  local source = anchor({})
  local session = chat.session(vim.api.nvim_get_current_tabpage(), util.root(source.buf), source)
  chat.insert(session, config, source.buf)
end

local function cache_get(key, config)
  local entry = state.cache[key]
  if entry and os.time() - entry.time <= config.limits.cache_ttl_s then
    return entry
  end
  state.cache[key] = nil
end

local function cache_put(key, value, config)
  state.cache_order = vim.tbl_filter(function(existing)
    return existing ~= key
  end, state.cache_order)
  state.cache[key] = { text = value.text, usage = value.usage, time = os.time() }
  state.cache_order[#state.cache_order + 1] = key
  while #state.cache_order > config.limits.cache_entries do
    state.cache[table.remove(state.cache_order, 1)] = nil
  end
end

local function limit_error(config)
  if state.requests >= config.limits.requests_per_session then
    return "ліміт запитів за сесію вичерпано"
  end
  if
    state.reserved_output_tokens + config.provider.max_output_tokens > config.limits.output_tokens_per_session
  then
    return "ліміт вихідних токенів за сесію вичерпано"
  end
  if state.last_started and (vim.uv.hrtime() - state.last_started) / 1000000 < config.limits.cooldown_ms then
    return "зачекайте перед наступним запитом (limits.cooldown_ms)"
  end
end

function M.request(action, opts)
  local config = ensure()
  opts = vim.deepcopy(opts or {})
  action = signals[action] or action
  local intent = chat_actions[action]
  local write = action == "write"
  opts.question = opts.question ~= "" and opts.question or (intent and intent.question)
  if write and (not opts.question or vim.trim(opts.question) == "") then
    return M.chat(false, action)
  end
  if opts.question and #opts.question > config.context.max_question_bytes then
    util.notify("питання перевищує context.max_question_bytes", vim.log.levels.WARN)
    return false
  end
  if not intent and not vim.tbl_contains(actions, action) then
    util.notify("невідома дія", vim.log.levels.ERROR)
    return false
  end
  local level = opts.level or ((intent or action == "explain") and "explain") or config.level
  if not vim.tbl_contains(levels, level) then
    util.notify("невідомий рівень підказки", vim.log.levels.ERROR)
    return false
  end
  local endpoint, err = security.endpoint(config)
  if not endpoint then
    util.notify(err, vim.log.levels.ERROR)
    return false
  end
  local source = anchor(opts)
  local buf = source.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    util.notify(
      "відкрийте вихідний файл і запустіть команду з нього",
      vim.log.levels.WARN
    )
    return false
  end
  if write and vim.api.nvim_buf_get_name(buf) == "" then
    util.notify(
      "відкрийте вихідний файл для цієї пропозиції",
      vim.log.levels.WARN
    )
    return false
  end
  local root = util.root(buf)
  local tab = vim.api.nvim_get_current_tabpage()
  local session
  if intent then
    session = chat.session(tab, root, source)
    if not show_chat(session, config, false) then
      return false
    end
    opts.focus, opts.references = intent.focus, intent.references
  end
  opts.buf, opts.cursor, opts.column, opts.level, opts.write = buf, source.cursor, source.column, level, write
  opts.includes = state.includes[root] or {}
  M.cancel(true)
  ui.close()
  local generation = state.generation
  local active = { buf = buf, session = session }
  state.active = active
  local chat_view
  if session then
    chat_view = chat.begin(session, security.redact(opts.question or "", config), write)
    active.view = chat_view
  else
    util.notify("збираю локальний контекст...")
  end

  local function close_preview()
    if active.preview and active.preview == ui.current then
      ui.current.on_close = nil
      ui.close()
    end
    active.preview = nil
  end

  local function reject(message, severity)
    state.active = nil
    close_preview()
    if chat_view then
      chat_view.finish(message, "запит не надіслано")
    end
    util.notify(message, severity or vim.log.levels.WARN)
  end

  local function prepare(snapshot, history, history_snapshots)
    if state.generation ~= generation then
      return
    end
    local payload =
      require("mentor.prompt").build(snapshot, action, level, opts.question, opts.expert, config, history)
    local cache_key = util.hash(endpoint .. "\0" .. vim.json.encode(payload))
    state.last = { buf = buf, action = action, opts = opts, snapshot = snapshot, session = session }
    local function escalation(target)
      local next_opts = vim.deepcopy(opts)
      next_opts.level = target
      M.request(action, next_opts)
    end
    local function result_view()
      return chat_view
        or ui.result(snapshot, action, level, config, {
          close = function()
            if state.active == active then
              M.cancel(true)
            end
          end,
          level = escalation,
        })
    end
    if chat_view then
      chat_view.ready(snapshot, history_snapshots)
    end
    local busy = false
    local grant_key = util.hash(root .. "\0" .. endpoint)
    local function send(cached)
      if busy or state.generation ~= generation then
        return
      end
      busy = true
      context.validate(snapshot, config, function(valid, validation_err)
        busy = false
        if state.generation ~= generation then
          return
        end
        if not valid then
          reject(validation_err)
          return
        end
        if cached then
          close_preview()
          state.active = nil
          result_view().finish(cached.text, "кеш · без API", true)
          state.last.text = cached.text
          event("cache", { action = action, file = snapshot.context.file, level = level })
          return
        end
        local budget_err = limit_error(config)
        if budget_err then
          reject(budget_err)
          return
        end
        local key, key_err = security.key(config)
        if not key then
          reject(key_err, vim.log.levels.ERROR)
          return
        end
        if config.privacy.consent == "session" then
          state.grants[grant_key] = true
        end
        state.requests = state.requests + 1
        state.reserved_output_tokens = state.reserved_output_tokens + config.provider.max_output_tokens
        state.last_started = vim.uv.hrtime()
        close_preview()
        local view = result_view()
        active.view = view
        if chat_view then
          chat_view.start()
        end
        event(
          "request",
          { action = action, file = snapshot.context.file, level = level, model = payload.model }
        )
        active.job = require("mentor.provider").request(payload, config, {
          delta = function(delta)
            if state.generation == generation then
              view.delta(delta)
            end
          end,
          done = function(result)
            if state.generation ~= generation then
              return
            end
            local usage = result.usage or {}
            state.actual_input_tokens = state.actual_input_tokens
              + math.max(0, tonumber(usage.input_tokens or usage.prompt_tokens) or 0)
            state.actual_output_tokens = state.actual_output_tokens
              + math.max(0, tonumber(usage.output_tokens or usage.completion_tokens) or 0)
            if result.error then
              state.active = nil
              view.finish(
                (result.text or "") .. "\n\nЗапит не завершено: " .. result.error,
                "помилка"
              )
              event("error", { action = action, reason = result.error })
              return
            end
            context.validate(snapshot, config, function(current, reason)
              if state.generation ~= generation then
                return
              end
              state.active = nil
              if not current then
                view.finish(
                  result.text .. "\n\nЗнімок застарів: " .. reason,
                  "контекст змінився"
                )
                event("stale", { action = action })
                return
              end
              cache_put(cache_key, result, config)
              view.finish(result.text, "готово · " .. payload.model, true)
              state.last.text = result.text
              event("answer", { action = action, file = snapshot.context.file, level = level })
            end, history_snapshots)
          end,
        })
      end, history_snapshots)
    end
    active.snapshot, active.history = snapshot, history_snapshots
    local cached = not opts.preview_only and cache_get(cache_key, config)
    if cached then
      send(cached)
    elseif config.privacy.consent == "session" and state.grants[grant_key] and not opts.preview_only then
      send()
    elseif session and tab ~= vim.api.nvim_get_current_tabpage() then
      reject("вкладка змінилася до перегляду запиту")
    else
      active.preview = ui.preview(snapshot, payload, config, send, {
        on_close = function()
          if state.generation == generation then
            M.cancel(true)
          end
        end,
      })
    end
  end

  local function collected(snapshot, collect_err)
    if state.generation ~= generation then
      return
    end
    if not snapshot then
      reject(collect_err)
      return
    end
    if session then
      chat.history(session, config, function(history, history_snapshots)
        prepare(snapshot, history, history_snapshots)
      end)
    else
      prepare(snapshot)
    end
  end
  if action == "discuss" and vim.api.nvim_buf_get_name(buf) == "" and not opts.range then
    local empty = {
      file = "",
      first = 1,
      last = 1,
      scope = "dialogue",
      code = "",
      diagnostics = {},
      related = {},
      limitations = { "No source code attached." },
    }
    collected({
      context = empty,
      sources = {},
      root = root,
      buf = buf,
      redactions = 0,
      bytes = #vim.json.encode(empty),
    })
  else
    context.collect(buf, opts, config, collected)
  end
  return true
end

function M.set_mode(mode)
  local config = ensure()
  if not vim.tbl_contains({ "silent", "active", "pair" }, mode) then
    util.notify("mode: silent | active | pair")
    return
  end
  config.mode = mode
  observer.setup(config)
  event("mode", { value = mode })
  util.notify("режим " .. mode .. " · автоматичних API-запитів немає")
end

function M.local_hints(buf)
  local config = ensure()
  buf = buf or current_source()
  local lines = {
    "# Локальні підказки · без API",
    "",
    "Джерело: діагностика редактора. Це повідомлення інструментів, а не підтверджені висновки ментора.",
    "",
  }
  local count = 0
  if vim.api.nvim_buf_is_valid(buf) then
    for _, d in ipairs(vim.diagnostic.get(buf)) do
      lines[#lines + 1] = string.format(
        "L%d · %s: %s",
        d.lnum + 1,
        tostring(d.source or "diagnostic"),
        util.safe_text(d.message)
      )
      count = count + 1
      if count >= 20 then
        break
      end
    end
  end
  if count == 0 then
    lines[#lines + 1] =
      "Діагностика порожня. Для навідного запитання: :Mentor hint"
  end
  ui.open("Mentor · локально", lines, config)
end

function M.status()
  local c = ensure()
  return {
    version = M.version,
    mode = c.mode,
    level = c.level,
    model = c.provider.model,
    endpoint = c.provider.endpoint,
    active = state.active ~= nil,
    requests = state.requests,
    request_limit = c.limits.requests_per_session,
    reserved_output_tokens = state.reserved_output_tokens,
    actual_input_tokens = state.actual_input_tokens,
    actual_output_tokens = state.actual_output_tokens,
    consent = c.privacy.consent,
    automatic_cloud_requests = false,
  }
end

local function show_status()
  local lines = { "# Mentor · стан сесії", "" }
  local status = M.status()
  for _, key in ipairs({
    "version",
    "mode",
    "level",
    "model",
    "endpoint",
    "consent",
    "active",
    "requests",
    "request_limit",
    "reserved_output_tokens",
    "actual_input_tokens",
    "actual_output_tokens",
    "automatic_cloud_requests",
  }) do
    lines[#lines + 1] = key .. ": " .. tostring(status[key])
  end
  lines[#lines + 1] =
    "\nЛіміти токенів не є грошовим бюджетом. Враховано лише цю сесію Neovim."
  ui.open("Mentor · стан", lines, ensure())
end

function M.recap()
  local lines = {
    "# Підсумок сесії · локальний журнал",
    "",
    "Фіксуються лише дії ментора. Зміни коду, засвоєння знань і результати тестів не вгадуються.",
    "",
  }
  for _, item in ipairs(state.events) do
    lines[#lines + 1] = string.format(
      "%s · %s · %s %s %s",
      item.time,
      item.kind,
      item.action or item.value or "",
      item.file or "",
      item.level or item.reason or ""
    )
  end
  if #state.events == 0 then
    lines[#lines + 1] = "Подій ще немає."
  end
  ui.open("Mentor · recap", lines, ensure())
end

local function memory_command(command, args)
  local config = ensure()
  local root = util.root(current_source())
  local scope = args[1] or "project"
  if scope ~= "project" and scope ~= "developer" then
    util.notify("scope: project | developer", vim.log.levels.ERROR)
    return
  end
  local memory = require("mentor.memory")
  if command == "memory" then
    local data, err = memory.read(config, root, scope)
    if not data then
      util.notify(err, vim.log.levels.ERROR)
      return
    end
    local lines = {
      "# Навчальні нотатки · " .. scope,
      "",
      "Лише явно збережені вами. Нотатки не додаються до API-запитів.",
      "",
    }
    for _, note in ipairs(data.notes) do
      lines[#lines + 1] = string.format("[%d] %s", note.id, note.date)
      vim.list_extend(lines, vim.split(note.text, "\n", { plain = true }))
      lines[#lines + 1] = ""
    end
    ui.open("Mentor · пам’ять", lines, config)
    return
  end
  local function completed(ok, err)
    if ok then
      event(command, { value = scope })
      util.notify("нотатки: " .. command)
    else
      util.notify(err, vim.log.levels.ERROR)
    end
  end
  if command == "remember" then
    local text = table.concat(vim.list_slice(args, 2), " ")
    if text == "" then
      vim.ui.input({ prompt = "Mentor · висновок для збереження: " }, function(value)
        if value then
          completed(memory.remember(config, root, scope, value))
        end
      end)
    else
      completed(memory.remember(config, root, scope, text))
    end
  elseif command == "edit" then
    local data, err = memory.read(config, root, scope)
    if not data then
      util.notify(err, vim.log.levels.ERROR)
      return
    end
    local selected
    for _, note in ipairs(data.notes) do
      if note.id == tonumber(args[2]) then
        selected = note
      end
    end
    if not selected then
      util.notify("note not found", vim.log.levels.ERROR)
      return
    end
    local text = table.concat(vim.list_slice(args, 3), " ")
    if text == "" then
      vim.ui.input(
        { prompt = "Mentor · редагування нотатки: ", default = selected.text },
        function(value)
          if value then
            completed(memory.edit(config, root, scope, selected.id, value))
          end
        end
      )
    else
      completed(memory.edit(config, root, scope, selected.id, text))
    end
  elseif command == "forget" then
    completed(memory.forget(config, root, scope, args[2] or ""))
  elseif command == "export" then
    completed(memory.export(config, root, scope, table.concat(vim.list_slice(args, 2), " ")))
  end
end

function M.command(command_opts)
  local config = ensure()
  local args = vim.deepcopy(command_opts.fargs or {})
  local action = table.remove(args, 1)
  if not action or action == "chat" or action == "toggle" or (action == "discuss" and #args == 0) then
    M.chat(action == "toggle")
  elseif action == "insert" then
    M.insert()
  elseif action == "new" then
    local source = anchor({})
    local session = chat.session(vim.api.nvim_get_current_tabpage(), util.root(source.buf), source)
    if state.active and state.active.session == session then
      M.cancel(true)
    end
    if state.last and state.last.session == session then
      state.last = nil
    end
    chat.clear(session)
    show_chat(session, config, true)
  elseif signals[action] or vim.tbl_contains(actions, action) or action == "preview" then
    local opts = {
      range = command_opts.range and command_opts.range > 0 and { command_opts.line1, command_opts.line2 }
        or nil,
      preview_only = action == "preview",
    }
    local question = {}
    for _, arg in ipairs(args) do
      if arg == "--expert" then
        opts.expert = true
      elseif
        action ~= "discuss"
        and action ~= "write"
        and vim.tbl_contains(levels, arg)
        and not opts.level
      then
        opts.level = arg
      else
        question[#question + 1] = arg
      end
    end
    opts.question = table.concat(question, " ")
    M.request(action == "preview" and "hint" or action, opts)
  elseif action == "cancel" then
    M.cancel()
  elseif action == "mode" then
    if args[1] then
      M.set_mode(args[1])
    else
      vim.ui.select({ "silent", "active", "pair" }, { prompt = "Mentor · режим" }, function(value)
        if value then
          M.set_mode(value)
        end
      end)
    end
  elseif action == "level" then
    local function set(value)
      if value and vim.tbl_contains(levels, value) then
        config.level = value
        util.notify("рівень " .. value)
      end
    end
    if args[1] then
      if not vim.tbl_contains(levels, args[1]) then
        util.notify("level: " .. table.concat(levels, " | "))
        return
      end
      set(args[1])
    else
      vim.ui.select(levels, { prompt = "Mentor · глибина підказки" }, set)
    end
  elseif action == "local" then
    M.local_hints()
  elseif action == "status" then
    show_status()
  elseif action == "recap" then
    M.recap()
  elseif action == "open" then
    if state.last and state.last.session then
      local session = state.last.session
      if session.tab == vim.api.nvim_get_current_tabpage() then
        show_chat(session, config, true)
      else
        util.notify("попередня розмова в іншій вкладці")
      end
    elseif state.last and state.last.text then
      local last = state.last
      local view = ui.result(last.snapshot, last.action, last.opts.level, config, {
        level = function(target)
          local opts = vim.deepcopy(last.opts)
          opts.level = target
          M.request(last.action, opts)
        end,
      })
      view.finish(
        last.text,
        "попередня відповідь · перевірте актуальність"
      )
    else
      util.notify("попередньої відповіді немає")
    end
  elseif action == "include" or action == "exclude" then
    local buf = current_source()
    local root = util.root(buf)
    local path = table.concat(args, " ")
    if path == "" then
      util.notify("пов’язані файли: " .. table.concat(state.includes[root] or {}, ", "))
      return
    end
    path = util.real(path:sub(1, 1) == "/" and path or root .. "/" .. path)
    if action == "exclude" then
      state.includes[root] = vim.tbl_filter(function(value)
        return value ~= path
      end, state.includes[root] or {})
      util.notify("файл вилучено з контексту")
    else
      security.check(path, root, config, function(allowed, reason)
        if not allowed then
          util.notify(reason, vim.log.levels.WARN)
          return
        end
        local includes = state.includes[root] or {}
        if #includes >= config.context.max_related then
          util.notify("досягнуто context.max_related")
          return
        end
        if not vim.tbl_contains(includes, path) then
          includes[#includes + 1] = path
        end
        state.includes[root] = includes
        util.notify(
          "додано до наступного перегляду: " .. util.relative(path, root)
        )
      end)
    end
  elseif
    action == "memory"
    or action == "remember"
    or action == "forget"
    or action == "export"
    or action == "edit"
  then
    memory_command(action, args)
  elseif action == "clear" then
    M.cancel(true)
    ui.close()
    chat.reset()
    state.cache, state.cache_order, state.grants, state.includes, state.events, state.last =
      {}, {}, {}, {}, {}, nil
    util.notify(
      "контекст, кеш і дозволи очищено; ліміти витрат збережено"
    )
  else
    util.notify("невідома команда: " .. action, vim.log.levels.ERROR)
  end
end

function M.register()
  vim.api.nvim_create_user_command("Mentor", M.command, {
    nargs = "*",
    range = true,
    desc = "Contextual development mentor",
    complete = function(lead, line)
      local words = vim.split(line, "%s+", { trimempty = true })
      local options = #words <= 2 and commands
        or ((words[2] == "mode" and { "silent", "active", "pair" }) or levels)
      return vim.tbl_filter(function(value)
        return value:sub(1, #lead) == lead
      end, options)
    end,
  })
end

function M.setup(opts)
  local config = require("mentor.config").resolve(opts)
  local endpoint, err = security.endpoint(config)
  assert(endpoint, "mentor: " .. tostring(err))
  M.cancel(true)
  ui.close()
  chat.reset()
  state.config = config
  state.cache, state.cache_order, state.grants, state.last = {}, {}, {}, nil
  M.register()
  observer.setup(config)
  local group = vim.api.nvim_create_augroup("MentorLifecycle", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWipeout", "BufFilePost" }, {
    group = group,
    callback = function(event_opts)
      local active = state.active
      if not active then
        return
      end
      local changed = active.buf == event_opts.buf
      for _, source in ipairs(active.snapshot and active.snapshot.sources or {}) do
        changed = changed or source.buf == event_opts.buf
      end
      for _, snapshot in ipairs(active.history or {}) do
        changed = changed or snapshot.buf == event_opts.buf
        for _, source in ipairs(snapshot.sources) do
          changed = changed or source.buf == event_opts.buf
        end
      end
      if changed then
        M.cancel(true)
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      vim.schedule(chat.prune)
    end,
  })
  vim.api.nvim_create_autocmd({ "VimResized", "TabEnter" }, { group = group, callback = chat.resize })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.cancel(true)
      observer.stop()
    end,
  })
  for _, action in ipairs({ "hint", "review", "explain" }) do
    local plug = "<Plug>(Mentor" .. action:sub(1, 1):upper() .. action:sub(2) .. ")"
    vim.keymap.set("n", plug, function()
      M.request(action)
    end, { desc = "Mentor " .. action })
    vim.keymap.set("x", plug, function()
      local first, last = vim.fn.line("v"), vim.fn.line(".")
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
      M.request(action, { range = { math.min(first, last), math.max(first, last) } })
    end, { desc = "Mentor " .. action .. " selection" })
  end
  vim.keymap.set("n", "<Plug>(MentorChat)", function()
    M.chat(true)
  end, { desc = "Toggle Mentor chat" })
  vim.keymap.set("n", "<Plug>(MentorWrite)", function()
    M.chat(false, "write")
  end, { desc = "Propose code for the current file" })
  vim.keymap.set("n", "<Plug>(MentorInsert)", M.insert, { desc = "Preview inserting the proposed code" })
  for name, intent in pairs(chat_actions) do
    if intent.plug then
      local plug = "<Plug>(Mentor" .. intent.plug .. ")"
      vim.keymap.set("n", plug, function()
        M.request(name)
      end, { desc = intent.question })
      if intent.focus == "function" then
        vim.keymap.set("x", plug, function()
          local first, last = vim.fn.line("v"), vim.fn.line(".")
          vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
          M.request(name, { range = { math.min(first, last), math.max(first, last) } })
        end, { desc = intent.question })
      end
    end
  end
  return M
end

return M
