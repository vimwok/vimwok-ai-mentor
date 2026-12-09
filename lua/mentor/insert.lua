local api = vim.api
local ui = require("mentor.ui")
local util = require("mentor.util")
local M = {}

local preamble_nodes = {
  package_clause = true,
  package_declaration = true,
  import_declaration = true,
  import_statement = true,
  import_from_statement = true,
  future_import_statement = true,
  hash_bang_line = true,
  shebang = true,
  inner_attribute_item = true,
}

function M.plan(buf, cursor)
  local ok, root = pcall(function()
    return vim.treesitter.get_parser(buf):parse()[1]:root()
  end)
  if not ok or root:has_error() then
    return nil, "Tree-sitter не визначив межі коду в цьому файлі"
  end
  local row = cursor - 1
  local filetype = vim.bo[buf].filetype
  local after, preamble_end = row, 0
  local in_preamble = true
  local comments_start, comments_end, final_return
  local ranges = {}
  for child in root:iter_children() do
    if child:named() then
      local kind = child:type()
      local first, _, last, col = child:range()
      last = last + (col > 0 and 1 or 0)
      ranges[#ranges + 1] = { first, last }
      if kind:find("comment", 1, true) then
        -- Keep comments attached to the declaration that follows them.
        comments_start = comments_end == first and comments_start or first
        comments_end = last
        if first <= row and row < last then
          after = comments_start
        end
      else
        local expression = kind == "expression_statement" and child:named_child(0)
        local header_string = (
          filetype == "python"
          or filetype:match("^javascript")
          or filetype:match("^typescript")
        )
          and expression
          and expression:type() == "string"
        if in_preamble and (preamble_nodes[kind] or header_string) then
          preamble_end = last
        else
          in_preamble = false
        end
        if first <= row and row < last or first < after and after < last then
          after = last
        end
        local is_lua_return = filetype == "lua" and kind == "return_statement"
        final_return = is_lua_return and (comments_end == first and comments_start or first) or nil
        comments_start, comments_end = nil, nil
      end
    end
  end
  after = math.min(math.max(after, preamble_end), final_return or api.nvim_buf_line_count(buf))
  for _, range in ipairs(ranges) do
    if range[1] < after and after < range[2] then
      return nil, "вставлення розірвало б наявний фрагмент"
    end
  end
  return after
end

function M.extract(text)
  text = text:gsub("\r\n", "\n")
  if util.safe_text(text) ~= text then
    return nil
  end
  local fence, snippet
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    if fence then
      local closing = line:match("^ ? ? ?(" .. fence:sub(1, 1) .. "+)[ \t]*$")
      if closing and #closing >= #fence then
        fence = nil
      else
        snippet[#snippet + 1] = line
      end
    else
      local run, info = line:match("^ ? ? ?([`~]+)%s*(%S*)")
      if run and #run >= 3 and run == run:sub(1, 1):rep(#run) then
        if snippet or info:lower() == "diff" or info:lower() == "patch" then
          return nil
        end
        fence, snippet = run, {}
      end
    end
  end
  if fence or not snippet then
    return nil
  end
  local first, last = 1, #snippet
  while first <= last and snippet[first]:match("^%s*$") do
    first = first + 1
  end
  while last >= first and snippet[last]:match("^%s*$") do
    last = last - 1
  end
  return first <= last and vim.list_slice(snippet, first, last) or nil
end

local function check(snapshot)
  local buf = snapshot.buf
  if
    not api.nvim_buf_is_valid(buf)
    or not api.nvim_buf_is_loaded(buf)
    or api.nvim_buf_get_name(buf) ~= snapshot.path
    or api.nvim_buf_get_changedtick(buf) ~= snapshot.tick
  then
    return "файл змінився після запиту · підготуйте нову пропозицію"
  end
  if not vim.bo[buf].modifiable or vim.bo[buf].readonly then
    return "буфер доступний лише для читання"
  end
end

function M.preview(snapshot, snippet, config, applied)
  local err = check(snapshot)
  if err then
    util.notify(err, vim.log.levels.WARN)
    return
  end
  local after, buf = snapshot.insert_after, snapshot.buf
  local before_line = after > 0 and api.nvim_buf_get_lines(buf, after - 1, after, false)[1]
  local next_line = api.nvim_buf_get_lines(buf, after, after + 1, false)[1]
  local lines = vim.deepcopy(snippet)
  local start = after + 1
  if before_line and before_line:match("%S") then
    table.insert(lines, 1, "")
    start = start + 1
  end
  if next_line and next_line:match("%S") then
    lines[#lines + 1] = ""
  end
  local content = {
    "# Вставлення коду",
    "",
    snapshot.context.file
      .. " · "
      .. (after > 0 and ("після L%d"):format(after) or "на початку файла"),
    "",
  }
  vim.list_extend(content, lines)
  local handle
  handle = ui.open("Mentor · перевірте вставлення", content, config, {
    source_buf = buf,
    footer = " y вставити · q скасувати ",
    keys = {
      y = function()
        if handle ~= ui.current then
          return
        end
        ui.close()
        local reason = check(snapshot)
        if reason then
          util.notify(reason, vim.log.levels.WARN)
          return
        end
        local ok, problem = pcall(api.nvim_buf_set_lines, buf, after, after, false, lines)
        if not ok then
          util.notify(tostring(problem), vim.log.levels.ERROR)
          return
        end
        applied(start)
      end,
    },
  })
end

return M
