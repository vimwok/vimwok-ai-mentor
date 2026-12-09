local M = {}

function M.notify(message, level)
  vim.notify("Mentor: " .. message, level or vim.log.levels.INFO)
end

function M.real(path)
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
  local real = vim.uv.fs_realpath(path)
  if real then
    return real
  end
  -- Resolve existing parents too: an unsaved file under a symlink may leave the project.
  local tail, parent = {}, path
  while parent and parent ~= "/" do
    table.insert(tail, 1, vim.fs.basename(parent))
    parent = vim.fs.dirname(parent)
    real = parent and vim.uv.fs_realpath(parent)
    if real then
      return vim.fs.normalize(real .. "/" .. table.concat(tail, "/"))
    end
  end
  return path
end

function M.inside(path, root)
  return path == root or path:sub(1, #root + 1) == root .. "/"
end

function M.root(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local start = name ~= "" and name or vim.fn.getcwd()
  return M.real(
    vim.fs.root(start, ".git")
      or vim.fs.root(start, { "go.mod", "package.json", "pyproject.toml", "Cargo.toml" })
      or (name ~= "" and vim.fs.dirname(name) or vim.fn.getcwd())
  )
end

function M.relative(path, root)
  return M.inside(path, root) and path:sub(#root + 2) or vim.fs.basename(path)
end

function M.read(path, limit)
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" or stat.size > limit then
    return nil
  end
  local fd = vim.uv.fs_open(path, "r", 0)
  if not fd then
    return nil
  end
  local data = vim.uv.fs_read(fd, limit + 1, 0)
  vim.uv.fs_close(fd)
  if not data or #data > limit or data:find("\0", 1, true) then
    return nil
  end
  return data
end

function M.hash(value)
  -- Vim's sha256() rejects Lua strings containing NUL; JSON encodes all separators safely.
  return vim.fn.sha256(vim.json.encode(value))
end

function M.schedule(callback)
  return vim.schedule_wrap(callback)
end

-- No shell, hooks, pager, external diff or filesystem monitor is involved.
function M.git(root, args, stdin, callback, max_bytes)
  local cmd =
    { "git", "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", root }
  vim.list_extend(cmd, args)
  local chunks, bytes, overflow, job = {}, 0, false, nil
  local ok, result = pcall(
    vim.system,
    cmd,
    {
      text = true,
      stdin = stdin,
      timeout = 1500,
      stderr = false,
      stdout = M.schedule(function(_, data)
        if not data or overflow then
          return
        end
        bytes = bytes + #data
        if bytes > (max_bytes or 65536) then
          overflow = true
          if job then
            job:kill(15)
          end
        else
          chunks[#chunks + 1] = data
        end
      end),
    },
    M.schedule(function(exit)
      callback({
        code = overflow and 125 or exit.code,
        stdout = overflow and "" or table.concat(chunks),
        stderr = "",
      })
    end)
  )
  if ok then
    job = result
  end
  if not ok then
    vim.schedule(function()
      callback({ code = 127, stdout = "", stderr = "git unavailable" })
    end)
  end
  return ok and job or nil
end

function M.safe_text(value)
  -- Provider output is text, never terminal control sequences or editor commands.
  return (value:gsub("[%z\1-\8\11-\31\127]", ""))
end

return M
