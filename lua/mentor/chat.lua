local api = vim.api
local util = require("mentor.util")
local context = require("mentor.context")
local insert = require("mentor.insert")
local M = {}
local sessions, panes = {}, {}
local namespace = api.nvim_create_namespace("MentorChat")

local function window(win)
  return win and api.nvim_win_is_valid(win)
end

local function scratch(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undolevels = -1
  vim.bo[buf].modeline = false
  vim.bo[buf].filetype = filetype
  return buf
end

function M.current()
  local pane = panes[api.nvim_get_current_tabpage()]
  local buf = api.nvim_get_current_buf()
  if pane and (buf == pane.session.transcript or buf == pane.session.composer) then
    return pane.session
  end
end

function M.visible()
  local pane = panes[api.nvim_get_current_tabpage()]
  return pane and pane.session
end

local function configure(win, composer)
  for option, value in pairs({
    number = false,
    relativenumber = false,
    cursorline = false,
    signcolumn = "yes:1",
    foldcolumn = "0",
    foldenable = false,
    spell = false,
    list = false,
    colorcolumn = "",
    statuscolumn = "",
    winhighlight = "Normal:NormalFloat,NormalNC:NormalFloat,EndOfBuffer:NormalFloat",
    wrap = true,
    linebreak = true,
    winfixwidth = true,
    winfixbuf = true,
    winfixheight = composer,
    conceallevel = 0,
  }) do
    vim.wo[win][option] = value
  end
  api.nvim_win_call(win, function()
    vim.opt_local.fillchars:append({ eob = " " })
  end)
end

local function sidebar_width(maximum)
  return math.max(1, math.min(maximum, math.floor(vim.o.columns * 0.48)))
end

function M.resize()
  local pane = panes[api.nvim_get_current_tabpage()]
  if pane and window(pane.transcript) then
    pcall(api.nvim_win_set_width, pane.transcript, sidebar_width(pane.width))
  end
end

local function focus_source(session, buf, row, col)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local win = vim.fn.bufwinid(buf)
  if win < 0 then
    for _, candidate in ipairs(api.nvim_tabpage_list_wins(session.tab)) do
      if
        api.nvim_win_get_config(candidate).relative == ""
        and vim.bo[api.nvim_win_get_buf(candidate)].buftype == ""
      then
        win = candidate
        break
      end
    end
    if win < 0 then
      win = api.nvim_open_win(buf, false, { split = "left", win = -1 })
    else
      api.nvim_win_set_buf(win, buf)
    end
  end
  api.nvim_set_current_win(win)
  if row then
    row = math.min(row, api.nvim_buf_line_count(buf))
    local line = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    api.nvim_win_set_cursor(win, { row, math.min(col or 0, #line) })
    vim.cmd("normal! zv")
  end
end

local function hide(pane)
  if panes[pane.session.tab] ~= pane then
    return
  end
  panes[pane.session.tab] = nil
  if
    api.nvim_get_current_tabpage() == pane.session.tab
    and #api.nvim_tabpage_list_wins(pane.session.tab) <= 2
  then
    local buf = pane.session.anchor.buf
    local wins = api.nvim_tabpage_list_wins(pane.session.tab)
    if
      vim.iter(wins):all(function(win)
        return win == pane.transcript or win == pane.composer
      end)
    then
      focus_source(pane.session, api.nvim_buf_is_valid(buf) and buf or api.nvim_create_buf(true, false))
    end
  end
  for _, win in ipairs({ pane.composer, pane.transcript }) do
    if window(win) then
      pcall(api.nvim_win_close, win, true)
    end
  end
end

function M.hide()
  local pane = panes[api.nvim_get_current_tabpage()]
  if pane then
    hide(pane)
    return true
  end
  return false
end

local function render(session, follow)
  if not api.nvim_buf_is_valid(session.transcript) then
    return
  end
  local lines, headers, turns = {}, {}, {}
  local pane = panes[session.tab]
  local win = pane and pane.session == session and pane.transcript
  local tail = window(win) and api.nvim_win_get_cursor(win)[1] >= api.nvim_buf_line_count(session.transcript)
  local function append(text, turn, highlight)
    for _, line in ipairs(vim.split(util.safe_text(text), "\n", { plain = true })) do
      lines[#lines + 1] = line
      turns[#lines] = turn
      if highlight then
        headers[#headers + 1] = { #lines - 1, highlight }
      end
    end
  end
  if #session.turns == 0 then
    append("Запитайте про код у полі нижче.", nil, "Comment")
  end
  for _, turn in ipairs(session.turns) do
    append("Ви", turn, "Title")
    append(turn.question, turn)
    if turn.snapshot and turn.snapshot.context.file ~= "" then
      local code = turn.snapshot.context
      append(
        ("%s:%d-%d%s"):format(
          code.file,
          code.first,
          code.last,
          code.target and code.target.name and " · " .. code.target.name or ""
        ),
        turn,
        "Comment"
      )
    end
    append("", turn)
    append("Ментор · " .. turn.status, turn, turn.complete and "Title" or "Special")
    if turn.answer ~= "" then
      append("", turn)
      append(turn.answer, turn)
    end
    if turn.inserted then
      append("", turn)
      append(("Вставлено з L%d"):format(turn.inserted), turn, "Comment")
    elseif turn.snippet then
      append("", turn)
      if turn.snapshot.insert_after then
        append("p · Переглянути вставлення", turn, "Special")
      else
        append("Код у чаті · " .. turn.snapshot.insert_error, turn, "Comment")
      end
    end
    append("", turn)
  end
  session.lines = turns
  vim.bo[session.transcript].modifiable = true
  api.nvim_buf_set_lines(session.transcript, 0, -1, false, lines)
  vim.bo[session.transcript].modifiable = false
  api.nvim_buf_clear_namespace(session.transcript, namespace, 0, -1)
  for _, header in ipairs(headers) do
    api.nvim_buf_set_extmark(session.transcript, namespace, header[1], 0, { line_hl_group = header[2] })
  end
  if window(win) then
    if follow or tail then
      api.nvim_win_set_cursor(win, { #lines, 0 })
    end
    api.nvim_exec_autocmds("User", {
      pattern = "MentorChatUpdated",
      modeline = false,
      data = { buf = session.transcript, win = win },
    })
  end
end

function M.insert(session, config, buf)
  local turn
  if api.nvim_get_current_buf() == session.transcript then
    turn = session.lines[api.nvim_win_get_cursor(0)[1]]
  else
    for i = #session.turns, 1, -1 do
      local candidate = session.turns[i]
      if candidate.complete and candidate.write and candidate.snapshot.buf == buf then
        turn = candidate
        break
      end
    end
  end
  if not turn or not turn.snippet or turn.inserted then
    util.notify(
      "немає готового фрагмента для вставлення",
      vim.log.levels.WARN
    )
    return
  end
  if not turn.snapshot.insert_after then
    util.notify(turn.snapshot.insert_error, vim.log.levels.WARN)
    return
  end
  insert.preview(turn.snapshot, turn.snippet, config, function(row)
    turn.inserted = row
    render(session)
    focus_source(session, turn.snapshot.buf, row, 0)
  end)
end

local function jump(session)
  local row = api.nvim_win_get_cursor(0)[1]
  local turn = session.lines[row]
  if not turn or not turn.snapshot or turn.snapshot.context.file == "" then
    focus_source(session, session.anchor.buf, session.anchor.cursor, session.anchor.column)
    return
  end
  local snapshot = turn.snapshot
  local line = api.nvim_get_current_line()
  local function explicit_range(source)
    return tonumber(line:match("%f[%w_/%.%-]" .. vim.pesc(source.file) .. ":L?(%d+)"))
  end
  for _, source in ipairs(snapshot.context.related) do
    local target = explicit_range(source)
    if target and target >= source.first and target <= source.last then
      local path = snapshot.root .. "/" .. source.file
      if vim.uv.fs_stat(path) and util.real(path) == path then
        focus_source(session, vim.fn.bufadd(path), target)
        return
      end
    end
  end
  local source = snapshot.context
  local first_line = explicit_range(source) or tonumber(line:match("%f[%w]L(%d+)")) or source.first
  if api.nvim_buf_is_valid(snapshot.buf) and api.nvim_buf_get_name(snapshot.buf) == snapshot.path then
    focus_source(session, snapshot.buf, math.max(source.first, math.min(source.last, first_line)))
  end
end

function M.session(tab, root, anchor)
  sessions[tab] = sessions[tab] or {}
  local session = sessions[tab][root]
  if not session then
    session = { tab = tab, root = root, turns = {} }
    sessions[tab][root] = session
  end
  session.anchor = anchor
  return session
end

function M.show(session, config, submit, focus, action)
  local function composer_title(win)
    local label = session.compose_action == "write" and "Код для файла" or "Питання"
    vim.wo[win].winbar = "%#Special# " .. label .. " %*%< · Ctrl-S надіслати"
  end
  local pane = panes[session.tab]
  if pane and pane.session ~= session then
    hide(pane)
    pane = nil
  end
  if not pane then
    if not session.transcript then
      session.transcript = scratch("mentor-chat")
      session.composer = scratch("mentor-input")
      vim.bo[session.transcript].modifiable = false
      local function map(buf, mode, lhs, rhs)
        vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, nowait = true })
      end
      local function compose()
        local active = panes[session.tab]
        if active and window(active.composer) then
          api.nvim_set_current_win(active.composer)
          vim.cmd("startinsert!")
        end
      end
      local function send()
        local question = vim.trim(table.concat(api.nvim_buf_get_lines(session.composer, 0, -1, false), "\n"))
        if question ~= "" and submit(session, question, session.compose_action or "discuss") then
          session.compose_action = nil
          api.nvim_buf_set_lines(session.composer, 0, -1, false, { "" })
          local active = panes[session.tab]
          if active and active.session == session then
            composer_title(active.composer)
          end
        end
      end
      map(session.transcript, "n", "i", compose)
      map(session.transcript, "n", "<CR>", function()
        jump(session)
      end)
      map(session.transcript, "n", "p", function()
        M.insert(session, config)
      end)
      map(session.transcript, "n", "<Tab>", function()
        focus_source(session, session.anchor.buf)
      end)
      map(session.composer, "n", "<Tab>", function()
        local active = panes[session.tab]
        if active and window(active.transcript) then
          api.nvim_set_current_win(active.transcript)
        end
      end)
      map(session.composer, "n", "<CR>", send)
      map(session.composer, { "n", "i" }, "<C-s>", function()
        vim.cmd("stopinsert")
        send()
      end)
      for _, buf in ipairs({ session.transcript, session.composer }) do
        map(buf, "n", "q", M.hide)
      end
    end
    local width = sidebar_width(config.ui.sidebar_width)
    local ok, transcript =
      pcall(api.nvim_open_win, session.transcript, false, { split = "right", win = -1, width = width })
    if not ok then
      return nil, "замало місця для бічного чату"
    end
    configure(transcript, false)
    local height = math.max(1, math.min(3, api.nvim_win_get_height(transcript) - 4))
    local opened, composer = pcall(
      api.nvim_open_win,
      session.composer,
      false,
      { split = "below", win = transcript, height = height }
    )
    if not opened then
      api.nvim_win_close(transcript, true)
      return nil, "замало місця для поля питання"
    end
    configure(composer, true)
    vim.wo[transcript].winbar = "%#Title# Mentor %*%< · "
      .. util.safe_text(vim.fs.basename(session.root)):gsub("%%", "%%%%")
      .. " %= i Питання "
    composer_title(composer)
    pane =
      { session = session, transcript = transcript, composer = composer, width = config.ui.sidebar_width }
    panes[session.tab] = pane
    api.nvim_create_autocmd("WinClosed", {
      pattern = { tostring(transcript), tostring(composer) },
      callback = function()
        vim.schedule(function()
          hide(pane)
        end)
        return true
      end,
    })
    render(session, true)
  end
  if focus and window(pane.composer) then
    session.compose_action = action
    composer_title(pane.composer)
    api.nvim_set_current_win(pane.composer)
    vim.cmd("startinsert!")
  end
  return true
end

function M.begin(session, question, write)
  local turn =
    { question = question, status = "збираю контекст...", answer = "", write = write }
  session.turns[#session.turns + 1] = turn
  if #session.turns > 40 then
    table.remove(session.turns, 1)
  end
  render(session, true)
  local view, scheduled = {}, false
  function view.ready(snapshot, dependencies)
    turn.snapshot = snapshot
    turn.dependencies = dependencies
    turn.status = "очікує дозволу"
    render(session)
  end
  function view.start()
    turn.status = "відповідаю..."
    render(session)
  end
  function view.delta(delta)
    turn.answer = turn.answer .. delta
    if not scheduled then
      scheduled = true
      vim.defer_fn(function()
        scheduled = false
        render(session)
      end, 40)
    end
  end
  function view.finish(answer, status, complete)
    turn.answer, turn.status, turn.complete = answer or turn.answer, status, complete
    if write and complete then
      turn.snippet = insert.extract(turn.answer)
    end
    render(session)
  end
  return view
end

function M.history(session, config, callback)
  local turns = vim.list_slice(session.turns)
  local entries, sources, seen = {}, {}, {}
  local bytes = 2
  local function include(snapshot)
    if not seen[snapshot] then
      seen[snapshot] = true
      sources[#sources + 1] = snapshot
    end
  end
  local function collect(index)
    while index >= 1 and not turns[index].complete do
      index = index - 1
    end
    if index < 1 or #entries >= config.chat.history_turns then
      callback(entries, sources)
      return
    end
    local turn = turns[index]
    local entry = {
      question = turn.question,
      answer = require("mentor.security").redact(turn.answer, config),
    }
    local size = #vim.json.encode(entry) + 1
    if bytes + size > config.chat.history_bytes then
      callback(entries, sources)
      return
    end
    context.validate(turn.snapshot, config, function(valid)
      if valid then
        table.insert(entries, 1, entry)
        include(turn.snapshot)
        for _, dependency in ipairs(turn.dependencies or {}) do
          include(dependency)
        end
        bytes = bytes + size
      end
      collect(index - 1)
    end, turn.dependencies)
  end
  collect(#turns)
end

function M.reset()
  for _, pane in pairs(panes) do
    hide(pane)
  end
  for _, projects in pairs(sessions) do
    for _, session in pairs(projects) do
      for _, buf in ipairs({ session.transcript, session.composer }) do
        if api.nvim_buf_is_valid(buf) then
          api.nvim_buf_delete(buf, { force = true })
        end
      end
    end
  end
  sessions, panes = {}, {}
end

function M.clear(session)
  session.turns = {}
  if session.composer then
    api.nvim_buf_set_lines(session.composer, 0, -1, false, { "" })
    render(session)
  end
end

function M.prune()
  for tab, projects in pairs(sessions) do
    if not api.nvim_tabpage_is_valid(tab) then
      sessions[tab], panes[tab] = nil, nil
      for _, session in pairs(projects) do
        for _, buf in ipairs({ session.transcript, session.composer }) do
          if api.nvim_buf_is_valid(buf) then
            api.nvim_buf_delete(buf, { force = true })
          end
        end
      end
    end
  end
end

return M
