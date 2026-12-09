local util = require("mentor.util")
local security = require("mentor.security")
local M = {}
local function_nodes = {
  function_definition = true,
  function_declaration = true,
  function_expression = true,
  function_item = true,
  function_statement = true,
  local_function = true,
  method_definition = true,
  method_declaration = true,
  arrow_function = true,
  lambda = true,
  lambda_expression = true,
  closure_expression = true,
  constructor_declaration = true,
  destructor_definition = true,
}

local function function_range(buf, cursor, column)
  local available, parser = pcall(vim.treesitter.get_parser, buf)
  if not available or not parser then
    return nil
  end
  local parsed = pcall(function()
    parser:parse()
  end)
  if not parsed then
    return nil
  end
  local ok, node = pcall(vim.treesitter.get_node, { bufnr = buf, pos = { cursor - 1, column } })
  if not ok then
    return nil
  end
  while node do
    local kind = node:type()
    if function_nodes[kind] then
      local name = node:field("name")[1]
      local parent = node:parent()
      if not name and parent and (parent:type() == "variable_declarator" or parent:type() == "pair") then
        name = parent:field("name")[1] or parent:field("key")[1]
      end
      if not name and parent and parent:type() == "expression_list" and parent:named_child_count() == 1 then
        local assignment = parent:parent()
        if assignment and assignment:type() == "assignment_statement" then
          local variables = assignment:named_child(0)
          if variables and variables:type() == "variable_list" and variables:named_child_count() == 1 then
            name = variables:named_child(0)
          end
        end
      end
      local target
      if name then
        local token = name:field("method")[1] or name:field("field")[1] or name
        local row, col = token:start()
        target = { row = row, col = col, name = vim.treesitter.get_node_text(name, buf) }
      end
      local first, _, last, col = node:range()
      return { first + 1, last + (col > 0 and 1 or 0) }, target
    end
    node = node:parent()
  end
end

local function lsp(buf, method, params, timeout, callback)
  if #vim.lsp.get_clients({ bufnr = buf, method = method }) == 0 then
    callback({})
    return
  end
  local done, cancel = false, nil
  local timer = vim.uv.new_timer()
  local function finish(results)
    if done then
      return
    end
    done = true
    timer:stop()
    timer:close()
    callback(results or {})
  end
  timer:start(
    timeout,
    0,
    util.schedule(function()
      if cancel then
        cancel()
      end
      finish({})
    end)
  )
  local ok, result = pcall(vim.lsp.buf_request_all, buf, method, params, finish)
  if ok then
    cancel = result
  else
    finish({})
  end
end

local function byte_column(buf, row, col, encoding)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  if encoding == "utf-8" then
    return col
  elseif vim.fn.has("nvim-0.11") == 1 then
    return vim.str_byteindex(line, encoding, col, false)
  end
  local ok, value = pcall(vim.str_byteindex, line, col, encoding == "utf-16")
  return ok and value or #line
end

local function symbol_range(buf, results, cursor, column)
  local best, target
  local function walk(symbols, encoding)
    for _, symbol in ipairs(symbols or {}) do
      local range = symbol.range or (symbol.location and symbol.location.range)
      local last = range and (range["end"].line + ((range["end"].character or 1) > 0 and 1 or 0))
      if
        range
        and range.start.line < cursor
        and last >= cursor
        and (range.start.line ~= cursor - 1 or column >= byte_column(
          buf,
          cursor - 1,
          range.start.character or 0,
          encoding
        ))
        and (
          range["end"].line ~= cursor - 1
          or not range["end"].character
          or column < byte_column(buf, cursor - 1, range["end"].character, encoding)
        )
      then
        local first = range.start.line + 1
        if symbol.kind == 6 or symbol.kind == 9 or symbol.kind == 12 then
          if not best or last - first < best[2] - best[1] then
            best = { first, last }
            local start = symbol.selectionRange and symbol.selectionRange.start
            target = start
              and {
                row = start.line,
                col = byte_column(buf, start.line, start.character, encoding),
                name = symbol.name,
              }
          end
        end
        walk(symbol.children, encoding)
      end
    end
  end
  for _, id in ipairs(vim.tbl_keys(results)) do
    local client = vim.lsp.get_client_by_id(id)
    walk(results[id].result, client and client.offset_encoding or "utf-16")
  end
  return best, target
end

local function cursor_word(buf, row, column)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  return vim.api.nvim_buf_call(buf, function()
    local offset = 0
    while offset <= column do
      local word = vim.fn.matchstrpos(line, [[\k\+]], offset)
      if word[2] < 0 or word[2] > column then
        return nil
      end
      if word[3] > column then
        return { row = row, col = column, name = word[1] }
      end
      offset = word[3]
    end
  end)
end

local function position_params(buf, target, encoding, references)
  local text = vim.api.nvim_buf_get_lines(buf, target.row, target.row + 1, false)[1] or ""
  local col = math.min(target.col, #text)
  if encoding ~= "utf-8" then
    if vim.fn.has("nvim-0.11") == 1 then
      col = vim.str_utfindex(text, encoding, col, false)
    else
      local utf32, utf16 = vim.str_utfindex(text, col)
      col = encoding == "utf-16" and utf16 or utf32
    end
  end
  return {
    textDocument = vim.lsp.util.make_text_document_params(buf),
    position = { line = target.row, character = col },
    context = references and { includeDeclaration = false } or nil,
  }
end

local function locations(buf, target, method, config, callback)
  local clients = vim.lsp.get_clients({ bufnr = buf, method = method })
  if #clients == 0 then
    callback({}, false)
    return
  end
  local pending, results, ids = #clients, {}, {}
  local timer = assert(vim.uv.new_timer())
  local function finish()
    if timer:is_closing() then
      return
    end
    timer:close()
    for _, entry in ipairs(ids) do
      if entry.client.requests[entry.id] then
        entry.client:cancel_request(entry.id)
      end
    end
    callback(results, true)
  end
  timer:start(config.context.lsp_timeout_ms, 0, util.schedule(finish))
  local references = method == "textDocument/references"
  local function received(err, result)
    if timer:is_closing() then
      return
    end
    if not err and type(result) == "table" then
      vim.list_extend(results, (result.uri or result.targetUri) and { result } or result)
    end
    pending = pending - 1
    if pending == 0 then
      finish()
    end
  end
  for _, client in ipairs(clients) do
    local params = position_params(buf, target, client.offset_encoding, references)
    local ok, id
    if vim.fn.has("nvim-0.11") == 1 then
      ok, id = client:request(method, params, received, buf)
    else
      ok, id = client.request(method, params, received, buf)
    end
    if ok and id then
      ids[#ids + 1] = { client = client, id = id }
    else
      received()
    end
  end
end

local function buffer_ok(buf, config)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return false, "buffer closed"
  end
  if vim.bo[buf].buftype ~= "" or vim.bo[buf].binary then
    return false, "only ordinary text buffers can be shared"
  end
  local size = vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf))
  if size > config.context.max_file_bytes then
    return false, "buffer exceeds context.max_file_bytes"
  end
  local all = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  if all:find("\0", 1, true) then
    return false, "binary content"
  end
  if all:match("%-%-%-%-%-BEGIN [A-Z ]-PRIVATE KEY") then
    return false, "buffer contains a private key"
  end
  return true
end

local function numbered(lines, first, config)
  local result = {}
  for i, line in ipairs(lines) do
    result[i] = string.format("L%d: %s", first + i - 1, line)
  end
  return security.redact(table.concat(result, "\n"), config)
end

function M.collect(buf, opts, config, callback)
  opts = opts or {}
  local valid, err = buffer_ok(buf, config)
  if not valid then
    callback(nil, err)
    return
  end
  local path = vim.api.nvim_buf_get_name(buf)
  local root = util.root(buf)
  local win = vim.fn.bufwinid(buf)
  local position = win >= 0 and vim.api.nvim_win_get_cursor(win) or { 1, 0 }
  local cursor, column = opts.cursor or position[1], opts.column or position[2]
  cursor = math.max(1, math.min(cursor, vim.api.nvim_buf_line_count(buf)))
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local context = {
    file = util.relative(util.real(path), root),
    filetype = vim.bo[buf].filetype,
    cursor = cursor,
    cursor_column = opts.focus == "symbol" and column + 1 or nil,
    diagnostics = {},
    related = {},
    limitations = {},
  }
  local snapshot = { buf = buf, tick = tick, path = path, root = root, sources = {} }
  local redactions = 0
  local function redact(value)
    local text, count = security.redact(value, config)
    redactions = redactions + count
    return text
  end

  local function finish()
    if not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      callback(nil, "buffer changed while collecting context; request again")
      return
    end
    local encoded = vim.json.encode(context)
    if #encoded > config.context.max_bytes then
      callback(nil, "context exceeds max_bytes; select fewer lines or remove related files")
      return
    end
    snapshot.context, snapshot.redactions = context, redactions
    snapshot.bytes = #encoded
    callback(snapshot)
  end

  local function with_diff()
    if not config.context.git_diff then
      finish()
      return
    end
    util.git(
      root,
      { "diff", "--no-ext-diff", "--no-textconv", "--unified=2", "--", util.relative(util.real(path), root) },
      nil,
      function(result)
        if
          result.code == 0
          and result.stdout
          and #result.stdout <= math.floor(config.context.max_bytes / 3)
        then
          context.diff = redact(result.stdout)
          context.limitations[#context.limitations + 1] =
            "Git diff is unstaged disk content, not unsaved buffer edits."
          if #vim.json.encode(context) > config.context.max_bytes then
            context.diff = nil
            context.limitations[#context.limitations] = "Git diff omitted to fit the context budget."
          end
        else
          context.limitations[#context.limitations + 1] = "Git diff unavailable or too large; omitted."
        end
        finish()
      end
    )
  end

  local seen, related_count, reference_count = {}, 0, 0
  local function add_related(entries, index)
    while index <= #entries do
      local entry = entries[index]
      if entry.reference and reference_count < config.context.max_references then
        break
      elseif not entry.reference and related_count < config.context.max_related then
        break
      end
      index = index + 1
    end
    if index > #entries then
      with_diff()
      return
    end
    local entry = entries[index]
    local key = util.real(entry.path) .. ":" .. (entry.line or 1) .. ":" .. entry.origin
    if seen[key] then
      add_related(entries, index + 1)
      return
    end
    seen[key] = true
    security.check(entry.path, root, config, function(allowed)
      if allowed then
        local source_buf = vim.fn.bufnr(entry.path)
        local data, source
        if source_buf >= 0 and vim.api.nvim_buf_is_loaded(source_buf) then
          if buffer_ok(source_buf, config) then
            data = table.concat(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), "\n")
            source =
              { buf = source_buf, tick = vim.api.nvim_buf_get_changedtick(source_buf), path = entry.path }
          end
        else
          data = util.read(entry.path, config.context.max_file_bytes)
          source = data and { path = entry.path, hash = util.hash(data) }
        end
        if data and not data:match("%-%-%-%-%-BEGIN [A-Z ]-PRIVATE KEY") then
          local lines = vim.split(data, "\n", { plain = true })
          local first = math.max(1, (entry.line or 1) - (entry.reference and 2 or 0))
          local last =
            math.min(#lines, entry.reference and entry.line + 2 or first + config.context.related_lines - 1)
          local excerpt, count = numbered(vim.list_slice(lines, first, last), first, config)
          if first <= last and excerpt ~= "" and #excerpt <= math.floor(config.context.max_bytes / 4) then
            context.related[#context.related + 1] = {
              file = util.relative(util.real(entry.path), root),
              first = first,
              last = last,
              line = entry.line,
              code = excerpt,
              origin = entry.origin,
            }
            if #vim.json.encode(context) <= config.context.max_bytes then
              redactions = redactions + count
              snapshot.sources[#snapshot.sources + 1] = source
              if entry.reference then
                reference_count = reference_count + 1
              else
                related_count = related_count + 1
              end
            else
              table.remove(context.related)
            end
          end
        end
      end
      add_related(entries, index + 1)
    end)
  end

  local function dependencies(target)
    local requests = {}
    if config.context.lsp then
      if opts.references and target then
        requests[#requests + 1] = { method = "textDocument/references", target = target }
      end
      local definition = opts.focus == "symbol" and target
        or (not opts.focus and config.context.include_definition and { row = cursor - 1, col = column })
      if definition then
        requests[#requests + 1] = { method = "textDocument/definition", target = definition }
      end
    end
    if opts.references then
      context.limitations[#context.limitations + 1] =
        "Related LSP references are bounded, may be incomplete, and are not necessarily calls. Missing references or definitions do not prove absence."
    end
    local function assemble()
      local definitions, references = {}, {}
      for i = #requests, 1, -1 do
        local request = requests[i]
        local reference = request.method == "textDocument/references"
        local found, unique = {}, {}
        for _, location in ipairs(request.results) do
          local uri = type(location) == "table" and (location.uri or location.targetUri)
          local range = uri and (location.targetSelectionRange or location.range)
          if type(uri) == "string" and uri:match("^file:") and range and range.start then
            local ok, name = pcall(vim.uri_to_fname, uri)
            local row = range.start.line
            local key = uri .. ":" .. tostring(row)
            if ok and type(row) == "number" and row >= 0 and row % 1 == 0 and not unique[key] then
              unique[key] = true
              found[#found + 1] = {
                path = name,
                line = row + 1,
                reference = reference,
                origin = reference and "LSP reference" or "LSP definition under cursor",
              }
            end
          end
        end
        table.sort(found, function(a, b)
          if a.path == b.path then
            return a.line < b.line
          end
          return a.path < b.path
        end)
        -- Limit policy checks even when a server returns thousands of locations.
        vim.list_extend(
          reference and references or definitions,
          found,
          1,
          math.min(#found, 3 * (reference and config.context.max_references or config.context.max_related))
        )
        if not request.available then
          context.limitations[#context.limitations + 1] = reference and "No LSP reference provider attached."
            or "No LSP definition provider attached."
        end
      end
      for _, included in ipairs(opts.includes or {}) do
        definitions[#definitions + 1] = { path = included, origin = "user-selected" }
      end
      vim.list_extend(definitions, references)
      add_related(definitions, 1)
    end
    if #requests == 0 then
      assemble()
      return
    end
    local pending = #requests
    for _, request in ipairs(requests) do
      locations(buf, request.target, request.method, config, function(results, available)
        request.results, request.available = results, available
        pending = pending - 1
        if pending == 0 then
          assemble()
        end
      end)
    end
  end

  local function cursor_excerpt(lines)
    local count = math.min(lines, config.context.max_lines)
    local before = math.floor((count - 1) / 2)
    return { cursor - before, cursor + count - before - 1 }
  end

  local function capture(range, origin, target)
    if not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      callback(nil, "buffer changed while collecting context; request again")
      return
    end
    local total = vim.api.nvim_buf_line_count(buf)
    local excerpt = range or cursor_excerpt(config.context.fallback_lines)
    local first, last = math.max(1, excerpt[1]), math.min(total, excerpt[2])
    if last < first then
      callback(nil, "invalid selection")
      return
    end
    if last - first + 1 > config.context.max_lines then
      callback(nil, "symbol or selection exceeds context.max_lines; select a smaller excerpt")
      return
    end
    context.first, context.last, context.scope = first, last, origin or "bounded cursor excerpt"
    if opts.focus then
      context.target = { kind = opts.focus, name = target and redact(target.name or "") or nil }
      if opts.focus == "function" and not range then
        context.limitations[#context.limitations + 1] = "The enclosing function could not be located."
      end
    end
    local code, count = numbered(vim.api.nvim_buf_get_lines(buf, first - 1, last, false), first, config)
    context.code = code
    redactions = redactions + count
    if config.context.imports then
      local imports = {}
      for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, math.min(total, 100), false)) do
        if
          (i < first or i > last)
          and (
            line:match("^%s*import")
            or line:match("^%s*from .- import")
            or line:match("require%s*%(")
            or line:match("^%s*use ")
            or line:match("^%s*#include")
          )
        then
          imports[#imports + 1] = string.format("L%d: %s", i, line)
          if #imports == 15 then
            break
          end
        end
      end
      context.imports = redact(table.concat(imports, "\n"))
    end
    for _, d in ipairs(vim.diagnostic.get(buf)) do
      if d.lnum >= first - 1 and d.lnum < last then
        context.diagnostics[#context.diagnostics + 1] = {
          line = d.lnum + 1,
          severity = d.severity,
          source = redact(tostring(d.source or "diagnostic")),
          message = redact(d.message:sub(1, 800)),
        }
        if #context.diagnostics >= config.context.max_diagnostics then
          break
        end
      end
    end
    context.limitations[#context.limitations + 1] =
      "Bounded excerpt; unseen callers, tests and contracts are unknown. Diagnostics are tool reports, not independently verified facts."
    dependencies(target)
  end

  security.check(path, root, config, function(allowed, reason)
    if not allowed then
      callback(nil, "sharing blocked: " .. reason)
      return
    end
    if opts.write then
      snapshot.insert_after, snapshot.insert_error = require("mentor.insert").plan(buf, cursor)
      if snapshot.insert_after then
        context.insertion = { after_line = snapshot.insert_after }
      end
      local total = vim.api.nvim_buf_line_count(buf)
      if
        total <= config.context.max_lines
        and vim.api.nvim_buf_get_offset(buf, total) <= math.floor(config.context.max_bytes * 0.75)
      then
        capture({ 1, total }, "current file for code proposal")
      else
        capture(cursor_excerpt(config.context.fallback_lines), "cursor excerpt for code proposal")
      end
      return
    end
    if opts.range then
      capture(opts.range, "explicit line selection")
      return
    end
    if opts.focus == "symbol" then
      capture(cursor_excerpt(9), "symbol under cursor", cursor_word(buf, cursor - 1, column))
      return
    end
    local range, target = function_range(buf, cursor, column)
    if range then
      capture(range, "treesitter", target)
      return
    end
    if not config.context.lsp then
      capture()
      return
    end
    lsp(
      buf,
      "textDocument/documentSymbol",
      { textDocument = vim.lsp.util.make_text_document_params(buf) },
      config.context.lsp_timeout_ms,
      function(results)
        local found, anchor = symbol_range(buf, results, cursor, column)
        capture(found, found and "LSP document symbol" or nil, anchor)
      end
    )
  end)
end

function M.validate(snapshot, config, callback, additional)
  local sources, seen = {}, {}
  local function add(source)
    if not source.path then
      return
    end
    local key = table.concat({ source.path, source.buf or "", source.tick or source.hash or "" }, "\0")
    if not seen[key] then
      seen[key] = true
      sources[#sources + 1] = source
    end
  end
  local function include(item)
    add(item)
    for _, source in ipairs(item.sources) do
      add(source)
    end
  end
  include(snapshot)
  for _, item in ipairs(additional or {}) do
    include(item)
  end
  local function check(index)
    local source = sources[index]
    if not source then
      callback(true)
      return
    end
    if source.buf then
      if
        not vim.api.nvim_buf_is_valid(source.buf)
        or not vim.api.nvim_buf_is_loaded(source.buf)
        or vim.api.nvim_buf_get_changedtick(source.buf) ~= source.tick
        or vim.api.nvim_buf_get_name(source.buf) ~= source.path
      then
        callback(false, "source changed; prepare a fresh preview")
        return
      end
    elseif util.hash(util.read(source.path, config.context.max_file_bytes) or "") ~= source.hash then
      callback(false, "related file changed; prepare a fresh preview")
      return
    end
    security.check(source.path, snapshot.root, config, function(allowed, reason)
      if not allowed then
        callback(false, "sharing policy changed: " .. reason)
        return
      end
      check(index + 1)
    end)
  end
  check(1)
end

return M
