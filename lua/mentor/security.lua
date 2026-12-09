local util = require("mentor.util")
local M = {}

local forbidden = {
  "^%.env",
  "%.pem$",
  "%.key$",
  "%.p12$",
  "%.pfx$",
  "%.keystore$",
  "%.kdbx$",
  "^id_[er]",
  "^credentials",
  "^secrets?%.",
  "^%.netrc$",
  "^%.npmrc$",
  "^%.pypirc$",
  "^%.gitconfig$",
  "^authorized_keys$",
  "^known_hosts$",
}

local function glob_match(path, pattern)
  local ok, re = pcall(vim.fn.glob2regpat, pattern)
  return ok and vim.fn.match(path, re) >= 0
end

local function ignored(path, pattern)
  pattern = vim.trim(pattern):gsub("^/", "")
  if pattern == "" or pattern:sub(1, 1) == "#" then
    return false
  end
  -- Deliberately deny-only: a negation cannot undo a privacy exclusion.
  if pattern:sub(1, 1) == "!" then
    return false
  end
  if pattern:sub(-1) == "/" then
    pattern = pattern .. "**"
  end
  if glob_match(path, pattern) or glob_match(path, pattern .. "/**") then
    return true
  end
  if not pattern:find("/", 1, true) then
    for component in path:gmatch("[^/]+") do
      if glob_match(component, pattern) then
        return true
      end
    end
  end
  return glob_match(path, "**/" .. pattern)
end

function M.path(path, root, config)
  if path == "" or path:find("[%z\r\n]") then
    return false, "unnamed or invalid path"
  end
  path, root = util.real(path), util.real(root)
  if not util.inside(path, root) then
    return false, "path leaves the project (including symlinks)"
  end
  local rel = util.relative(path, root)
  for component in rel:lower():gmatch("[^/]+") do
    if component == ".git" or component == ".ssh" or component == ".aws" or component == ".gnupg" then
      return false, "private directory"
    end
    for _, pattern in ipairs(forbidden) do
      if component:match(pattern) then
        return false, "secret or credential file"
      end
    end
  end
  for _, pattern in ipairs(config.privacy.ignore) do
    if ignored(rel, pattern) then
      return false, "privacy.ignore"
    end
  end
  local policy_path = root .. "/.mentorignore"
  if vim.uv.fs_lstat(policy_path) then
    local content = util.read(policy_path, 32768)
    if not content then
      return false, "unreadable or oversized .mentorignore (fail closed)"
    end
    for pattern in content:gmatch("[^\r\n]+") do
      if ignored(rel, pattern) then
        return false, ".mentorignore"
      end
    end
  end
  return true
end

function M.check(path, root, config, callback)
  local allowed, reason = M.path(path, root, config)
  if not allowed then
    callback(false, reason)
    return
  end
  util.git(
    root,
    { "check-ignore", "--no-index", "-z", "--stdin" },
    util.relative(path, root) .. "\0",
    function(result)
      if result.code == 0 then
        callback(false, ".gitignore or Git excludes")
      elseif result.code == 1 then
        callback(true)
      elseif result.code == 128 and not vim.fs.root(root, ".git") then
        callback(true)
      else
        callback(false, "cannot verify Git ignore policy")
      end
    end
  )
end

function M.key(config)
  local key = vim.env[config.provider.api_key_env]
  if (not key or key == "") and config.provider.env_file then
    local content = util.read(config.provider.env_file, 65536)
    if not content then
      return nil, "cannot read configured env_file"
    end
    for line in content:gmatch("[^\r\n]+") do
      local name, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
      if not name then
        name, value = line:match("^%s*export%s+([%w_]+)%s*=%s*(.-)%s*$")
      end
      if name == config.provider.api_key_env then
        if value:sub(1, 1) == '"' or value:sub(1, 1) == "'" then
          local quote = value:sub(1, 1)
          local close = value:find(quote, 2, true)
          value = close and value:sub(2, close - 1) or ""
        else
          value = value:gsub("%s+#.*$", "")
        end
        key = value
        break
      end
    end
  end
  if not key or key == "" then
    if config.provider.require_api_key then
      return nil, "set " .. config.provider.api_key_env .. " or provider.env_file"
    end
    return ""
  end
  if key:find("[%c%s]") or #key > 4096 then
    return nil, "invalid API key format"
  end
  return key
end

function M.endpoint(config)
  local endpoint = config.provider.endpoint
  local scheme, authority, path = endpoint:match("^(https?)://([^/]+)(/.*)$")
  if not scheme or endpoint:find("[%c%s%?%#]") or authority:find("@", 1, true) then
    return nil, "endpoint must be an absolute HTTP(S) URL without credentials, query or fragment"
  end
  local host, port = authority:match("^([%w%.%-]+):(%d+)$")
  host = host or authority
  if not host:match("^[%w%.%-]+$") or (port and (tonumber(port) < 1 or tonumber(port) > 65535)) then
    return nil, "invalid endpoint host or port"
  end
  if
    scheme ~= "https"
    and not (config.provider.allow_insecure_localhost and (host == "localhost" or host == "127.0.0.1"))
  then
    return nil, "HTTPS required (HTTP allowed only for explicitly configured loopback servers)"
  end
  return scheme .. "://" .. authority .. path
end

function M.redact(text, config)
  if not config.privacy.redact_secrets then
    return text, 0
  end
  local count = 0
  local function replace(pattern)
    local n
    text, n = text:gsub(pattern, "[REDACTED]")
    count = count + n
  end
  local key = M.key(config)
  if key and #key > 0 then
    local escaped = key:gsub("([^%w])", "%%%1")
    replace(escaped)
  end
  replace("%-%-%-%-%-BEGIN [A-Z ]-PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [A-Z ]-PRIVATE KEY%-%-%-%-%-")
  replace("sk%-[%w_%-]+")
  replace("gh[pousr]_[%w_]+")
  replace("github_pat_[%w_]+")
  replace("AKIA[%u%d]+")
  replace("ASIA[%u%d]+")
  replace("xox[baprs]%-%w[%w%-]+")
  replace("eyJ[%w_%-]+%.[%w_%-]+%.[%w_%-]+")
  replace("https?://[^%s/:]+:[^%s/@]+@[^%s]+")
  local lines = vim.split(text, "\n", { plain = true })
  for i, line in ipairs(lines) do
    local lower = line:lower()
    if
      lower:match("[%w_]*password[%w_]*%s*[:=]")
      or lower:match("[%w_]*secret[%w_]*%s*[:=]")
      or lower:match("[%w_]*api[_%-]?key[%w_]*%s*[:=]")
      or lower:match("[%w_]*token[%w_]*%s*[:=]")
      or lower:match("authorization%s*[:=]")
    then
      lines[i] = "[REDACTED: credential assignment]"
      count = count + 1
    end
  end
  return table.concat(lines, "\n"), count
end

return M
