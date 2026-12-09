local util = require("mentor.util")
local security = require("mentor.security")
local M = {}

local function filename(config, root, scope)
  assert(scope == "project" or scope == "developer", "memory scope must be project or developer")
  return config.memory.dir
    .. "/"
    .. (scope == "developer" and "developer" or "project-" .. util.hash(root):sub(1, 24))
    .. ".json"
end

function M.read(config, root, scope)
  local path = filename(config, root, scope)
  local stat = vim.uv.fs_lstat(path)
  if not stat then
    return { version = 1, notes = {} }
  end
  if stat.type ~= "file" then
    return nil, "memory must be a regular file, not a symlink"
  end
  local content = util.read(path, 1048576)
  local ok, value = pcall(vim.json.decode, content or "")
  if not ok or type(value) ~= "table" or value.version ~= 1 or type(value.notes) ~= "table" then
    return nil, "memory is unreadable or invalid; preserve it and repair manually"
  end
  for _, note in ipairs(value.notes) do
    if
      type(note) ~= "table"
      or type(note.id) ~= "number"
      or type(note.text) ~= "string"
      or type(note.date) ~= "string"
    then
      return nil, "invalid memory note; repair manually"
    end
  end
  return value
end

local function atomic(path, content, replace)
  if not replace and vim.uv.fs_lstat(path) then
    return false, "destination already exists"
  end
  if vim.uv.fs_lstat(path) and vim.uv.fs_lstat(path).type ~= "file" then
    return false, "refusing non-regular destination"
  end
  local temporary = path .. ".tmp-" .. tostring(vim.uv.os_getpid()) .. "-" .. tostring(vim.uv.hrtime())
  local fd = vim.uv.fs_open(temporary, "wx", 384) -- 0600, exclusive creation
  if not fd then
    return false, "cannot create private memory file"
  end
  local written = vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_fsync(fd)
  vim.uv.fs_close(fd)
  if written ~= #content then
    vim.uv.fs_unlink(temporary)
    return false, "memory write failed"
  end
  -- Export uses link for an atomic no-clobber install; regular memory updates use rename.
  local ok = replace and vim.uv.fs_rename(temporary, path)
    or (not replace and vim.uv.fs_link(temporary, path))
  vim.uv.fs_unlink(temporary)
  return ok and true or false, ok and nil or "cannot install memory file"
end

local function write(config, root, scope, data)
  local dir = config.memory.dir
  local stat = vim.uv.fs_lstat(dir)
  if stat and stat.type ~= "directory" then
    return false, "memory directory must not be a symlink"
  end
  if not stat then
    local ok = pcall(vim.fn.mkdir, dir, "p", 448)
    if not ok then
      return false, "cannot create memory directory"
    end
  end
  if not vim.uv.fs_chmod(dir, 448) then
    return false, "cannot secure memory directory"
  end
  return atomic(filename(config, root, scope), vim.json.encode(data) .. "\n", true)
end

function M.remember(config, root, scope, text)
  if text == "" or #text > config.memory.max_note_bytes then
    return false, "note is empty or exceeds max_note_bytes"
  end
  local data, err = M.read(config, root, scope)
  if not data then
    return false, err
  end
  if #data.notes >= config.memory.max_notes then
    return false, "memory is full; delete an old note first"
  end
  local id = 1
  for _, note in ipairs(data.notes) do
    id = math.max(id, note.id + 1)
  end
  data.notes[#data.notes + 1] = {
    id = id,
    text = security.redact(text, config),
    date = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    confirmed_by_user = true,
  }
  return write(config, root, scope, data)
end

function M.forget(config, root, scope, id)
  local data, err = M.read(config, root, scope)
  if not data then
    return false, err
  end
  local before = #data.notes
  if id == "all" then
    data.notes = {}
  else
    data.notes = vim.tbl_filter(function(note)
      return note.id ~= tonumber(id)
    end, data.notes)
  end
  if before == #data.notes then
    return false, "note not found"
  end
  return write(config, root, scope, data)
end

function M.edit(config, root, scope, id, text)
  if text == "" or #text > config.memory.max_note_bytes then
    return false, "note is empty or exceeds max_note_bytes"
  end
  local data, err = M.read(config, root, scope)
  if not data then
    return false, err
  end
  for _, note in ipairs(data.notes) do
    if note.id == tonumber(id) then
      note.text = security.redact(text, config)
      note.date = os.date("!%Y-%m-%dT%H:%M:%SZ")
      note.confirmed_by_user = true
      return write(config, root, scope, data)
    end
  end
  return false, "note not found"
end

function M.export(config, root, scope, path)
  if path:sub(1, 1) ~= "/" then
    return false, "export requires an absolute destination"
  end
  local data, err = M.read(config, root, scope)
  if not data then
    return false, err
  end
  return atomic(path, vim.json.encode(data) .. "\n", false)
end

return M
