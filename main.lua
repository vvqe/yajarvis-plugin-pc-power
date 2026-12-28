-- Питание ПК: выключение/перезагрузка компьютеров в локальной сети.
-- Связка с сервисом jarvis-pc-power на каждом ПК (Node.js, порт 8765, токен в заголовке X-Token).
-- Голосовые команды работают без LLM (режим «Только команды» или «Свой пайплайн»).

local DEFAULT_PORT = 8765
local LEGACY_URL = "http://192.168.0.135:8765"
local PENDING_TTL_MS = 45000
local pending = nil -- { action = "shutdown" | "restart", computer = { name, url, token }, multiple = <bool>, expires = <ms> }

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function norm(text)
  local ok, t = pcall(jarvis.norm, tostring(text or ""))
  if ok and type(t) == "string" then
    return trim(t:gsub("%s+", " "))
  end
  t = tostring(text or ""):lower():gsub("ё", "е")
  t = t:gsub("[%.,%!%?;:%(%).%\"']", ""):gsub("%s+", " ")
  return trim(t)
end

-- Приводит значение поля «IP» к URL: «192.168.0.135» → «http://192.168.0.135:8765».
-- Понимает «IP», «IP:порт», «http://IP:порт», имя хоста и «*.local».
local function make_url(raw)
  local u = trim(raw)
  if u == "" then return "" end
  if u:match("^[%a][%w+.-]*://") and not u:match("^[Hh][Tt][Tt][Pp][Ss]?://") then
    return ""
  end
  if not u:match("^[Hh][Tt][Tt][Pp][Ss]?://") then u = "http://" .. u end
  local scheme, rest = u:match("^([%a][%w+.-]*)://(.*)$")
  if not scheme then return "" end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then return "" end
  rest = rest:gsub("/+$", "")
  local authority, path = rest:match("^([^/]*)(.*)$")
  if not authority or authority == "" then return "" end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^(%[.-%])%:?(%d*)$")
  else
    host, port = authority:match("^([^:]+)%:?(%d*)$")
  end
  if not host or host == "" then return "" end
  if port == "" then port = tostring(DEFAULT_PORT) end
  return scheme .. "://" .. host .. ":" .. port .. (path or "")
end

-- Список компьютеров из настроек. Старые настройки одного ПК (pc_url + token)
-- продолжают работать, пока список компьютеров ни разу не сохраняли.
local function parse_computers()
  local s = jarvis.settings or {}
  local out = {}
  local raw = s.computers
  if type(raw) == "table" then
    for _, item in ipairs(raw) do
      if type(item) == "table" then
        local ip = trim(item.ip)
        local url = make_url(ip)
        local tok = trim(item.token)
        if url ~= "" and tok ~= "" then
          local name = trim(item.name)
          if name == "" then name = ip end
          out[#out + 1] = { name = name, url = url, token = tok }
        end
      end
    end
    return out
  end
  local tok = trim(s.token)
  if tok ~= "" then
    local url = make_url(s.pc_url)
    if url == "" then url = LEGACY_URL end
    out[1] = { name = "Компьютер", url = url, token = tok }
  end
  return out
end

local function need_config()
  return "Не настроен ни один компьютер. Добавьте компьютер в настройках плагина."
end

local function list_names(list)
  local names = {}
  for _, c in ipairs(list) do names[#names + 1] = "«" .. c.name .. "»" end
  return table.concat(names, ", ")
end

-- Основа имени без последней буквы: «Кухня» → «кухн» (чтобы понимать «на кухне»).
local function name_stem(n)
  local len = utf8.len(n)
  if not len or len < 5 then return nil end
  local cut = utf8.offset(n, len)
  if not cut or cut <= 1 then return nil end
  local stem = n:sub(1, cut - 1)
  if (utf8.len(stem) or 0) < 4 then return nil end
  return stem
end

local function match_computer(t, list)
  local best, best_len = nil, -1
  for _, c in ipairs(list) do
    local n = norm(c.name)
    if n ~= "" then
      local hit = t:find(n, 1, true) ~= nil
      if not hit then
        local stem = name_stem(n)
        if stem then hit = t:find(stem, 1, true) ~= nil end
      end
      if hit then
        local l = utf8.len(n) or #n
        if l > best_len then best, best_len = c, l end
      end
    end
  end
  return best
end

local function find_by_name(list, name)
  local want = norm(name)
  if want == "" then return nil end
  for _, c in ipairs(list) do
    if norm(c.name) == want then return c end
  end
  for _, c in ipairs(list) do
    local n = norm(c.name)
    if n ~= "" and (utf8.len(n) or 0) >= 3 and (want:find(n, 1, true) or n:find(want, 1, true)) then
      return c
    end
  end
  return nil
end

-- Вызов сервиса на ПК. Возвращает (data, nil) или (nil, error_text).
local function call(target, action, method)
  if type(target) ~= "table" or trim(target.url) == "" or trim(target.token) == "" then
    return nil, "не указан адрес или токен сервиса на ПК"
  end
  local url = target.url .. "/" .. action
  local ok, resp = pcall(jarvis.fetch, url, {
    method = method or "GET",
    headers = {
      ["X-Token"] = target.token,
      ["Accept"] = "application/json",
    },
    timeout_ms = 5000,
  })
  if not ok then
    return nil, tostring(resp)
  end
  local data = nil
  if type(resp) == "table" and resp.body and resp.body ~= "" then
    local okj, decoded = pcall(jarvis.json.decode, resp.body)
    if okj then data = decoded end
  end
  if type(resp) == "table" and resp.ok then
    return data or { ok = true }
  end
  local msg = nil
  if type(data) == "table" and data.error then msg = tostring(data.error) end
  local status_code = type(resp) == "table" and resp.status or "?"
  return nil, msg or ("HTTP " .. tostring(status_code))
end

local function pc_label(target, multiple)
  if multiple and target then return " «" .. target.name .. "»" end
  return ""
end

local function execute(action, target, multiple)
  local data, err = call(target, action, "POST")
  if not data then
    return "Не удалось связаться с компьютером" .. pc_label(target, multiple) .. ": " .. tostring(err)
  end
  if data.dryRun then
    return "Проверка: команда отправлена, но на компьютере включён тестовый режим."
  end
  local delay = tonumber(data.delaySec) or 5
  local who = pc_label(target, multiple)
  if action == "shutdown" then
    return "Выключаю компьютер" .. who .. " через " .. tostring(delay) .. " секунд."
  end
  return "Перезагружаю компьютер" .. who .. " через " .. tostring(delay) .. " секунд."
end

local function cancel_on(target, multiple)
  local data, err = call(target, "abort", "POST")
  if not data then
    return "Не удалось связаться с компьютером" .. pc_label(target, multiple) .. ": " .. tostring(err)
  end
  if data.dryRun then
    return "Тестовый режим: отмена проверена."
  end
  if data.aborted then
    return "Отменил выключение компьютера" .. pc_label(target, multiple) .. "."
  end
  return "Выключение компьютера" .. pc_label(target, multiple) .. " не запланировано."
end

local function status_one(target, multiple)
  local data, err = call(target, "ping", "GET")
  if not data then
    return "Компьютер" .. pc_label(target, multiple) .. " не отвечает: " .. tostring(err)
  end
  if data.dryRun then
    return "Компьютер" .. pc_label(target, multiple) .. " на связи. Включён тестовый режим."
  end
  return "Компьютер" .. pc_label(target, multiple) .. " на связи."
end

local function has_pc(t, matched)
  if matched then return true end
  if t:find("комп", 1, true) or t:find("системник", 1, true) then return true end
  if t:find("windows", 1, true) or t:find("виндовс", 1, true) or t:find("винду", 1, true) then return true end
  if t:match("%f[%a]пк%f[%A]") then return true end
  return false
end

local function is_shutdown(t, matched)
  if not has_pc(t, matched) then return false end
  return t:find("выключ", 1, true) ~= nil
    or t:find("отключ", 1, true) ~= nil
    or t:find("заверши", 1, true) ~= nil
    or t:find("выруби", 1, true) ~= nil
    or t:find("погаси", 1, true) ~= nil
end

local function is_restart(t, matched)
  if not has_pc(t, matched) then return false end
  return t:find("перезагруз", 1, true) ~= nil
    or t:find("перезапуст", 1, true) ~= nil
    or t:find("ребут", 1, true) ~= nil
end

local function is_status(t, matched)
  if not has_pc(t, matched) then return false end
  return t:find("статус", 1, true) ~= nil
    or t:find("связ", 1, true) ~= nil
    or t:find("доступ", 1, true) ~= nil
    or t:find("работает", 1, true) ~= nil
    or t:find("проверь", 1, true) ~= nil
    or t:find("включен", 1, true) ~= nil
end

local function is_cancel(t)
  return t:find("отмен", 1, true) ~= nil
    or t:find("не выключай", 1, true) ~= nil
    or t:find("не перезагружай", 1, true) ~= nil
    or t:find("не надо выключать", 1, true) ~= nil
    or t:find("не надо перезагружать", 1, true) ~= nil
    or t == "нет"
    or t == "не надо"
    or t == "отбой"
end

local function is_confirm(t, action)
  if t == "да" or t == "ага" or t == "угу" or t == "ок" or t == "окей" then return true end
  if t:find("отмен", 1, true) or t:find("не надо", 1, true) or t:find("не нужно", 1, true) or t == "нет" then
    return false
  end
  if t:find("подтвержд", 1, true) then return true end
  if t:find("точно", 1, true) then return true end
  if t == "давай" or t == "давай да" then return true end
  if action == "shutdown" and (t:find("выключ", 1, true) or t:find("отключ", 1, true)) and t:find("да", 1, true) then
    return true
  end
  if action == "restart" and (t:find("перезагруз", 1, true) or t:find("перезапуст", 1, true)) and t:find("да", 1, true) then
    return true
  end
  return false
end

local function ask_which(verb, list)
  return "На каком компьютере " .. verb .. "? Доступны: " .. list_names(list) .. ". Скажите, например: «выключи компьютер " .. list[1].name .. "»."
end

local function command(text)
  local t = norm(text)
  local now = jarvis.now()
  if pending and now > pending.expires then pending = nil end

  if pending then
    if is_cancel(t) then
      pending = nil
      return "Отменено."
    end
    if is_confirm(t, pending.action) then
      local action = pending.action
      local target = pending.computer
      local multiple = pending.multiple
      pending = nil
      return execute(action, target, multiple)
    end
  end

  local list = parse_computers()
  local multiple = #list > 1
  local matched = match_computer(t, list)
  local current = matched
  if not current and #list == 1 then current = list[1] end

  if is_cancel(t) then
    if t:find("отмен", 1, true) and (has_pc(t, matched) or t:find("выключ", 1, true) or t:find("перезагруз", 1, true)) then
      if #list == 0 then return need_config() end
      if current then return cancel_on(current, multiple) end
      local parts = {}
      for _, c in ipairs(list) do parts[#parts + 1] = cancel_on(c, true) end
      return table.concat(parts, " ")
    end
    if has_pc(t, matched) then
      return "Хорошо, не выключаю компьютер."
    end
    return nil
  end

  if is_status(t, matched) then
    if #list == 0 then return need_config() end
    if current then return status_one(current, multiple) end
    local parts = {}
    for _, c in ipairs(list) do parts[#parts + 1] = status_one(c, true) end
    return table.concat(parts, " ")
  end

  if is_restart(t, matched) then
    if not current then
      if #list == 0 then return need_config() end
      return ask_which("перезагрузить", list)
    end
    pending = { action = "restart", computer = current, multiple = multiple, expires = now + PENDING_TTL_MS }
    return "Точно перезагрузить компьютер" .. pc_label(current, multiple) .. "? Скажите «подтверждаю» или «отмена»."
  end

  if is_shutdown(t, matched) then
    if not current then
      if #list == 0 then return need_config() end
      return ask_which("выключить", list)
    end
    pending = { action = "shutdown", computer = current, multiple = multiple, expires = now + PENDING_TTL_MS }
    return "Точно выключить компьютер" .. pc_label(current, multiple) .. "? Скажите «подтверждаю» или «отмена»."
  end

  return nil
end

local function tool_pc_power(args)
  local a = type(args) == "table" and args or {}
  local action = tostring(a.action or "")
  local list = parse_computers()
  local multiple = #list > 1
  local target = nil
  local explicit = trim(a.computer)
  if explicit ~= "" then
    target = find_by_name(list, explicit)
    if not target then
      if #list == 0 then return need_config() end
      return "Компьютер «" .. explicit .. "» не найден. Доступны: " .. list_names(list) .. "."
    end
  end

  if action == "status" then
    if #list == 0 then return need_config() end
    if target then return status_one(target, multiple) end
    if #list == 1 then return status_one(list[1], false) end
    local parts = {}
    for _, c in ipairs(list) do parts[#parts + 1] = status_one(c, true) end
    return table.concat(parts, " ")
  end

  if action == "cancel" then
    if #list == 0 then return need_config() end
    if target then return cancel_on(target, multiple) end
    if #list == 1 then return cancel_on(list[1], false) end
    local parts = {}
    for _, c in ipairs(list) do parts[#parts + 1] = cancel_on(c, true) end
    return table.concat(parts, " ")
  end

  if action == "shutdown" or action == "restart" then
    if not (a.confirm == true) then
      return "Нужно подтверждение пользователя. Спросите «Точно выключить компьютер?» и после явного «да» вызовите снова с confirm=true."
    end
    if #list == 0 then return need_config() end
    if not target then
      if #list == 1 then
        target = list[1]
      else
        return "Настроено несколько компьютеров (" .. list_names(list) .. "). Укажите параметр computer — имя компьютера из настроек."
      end
    end
    return execute(action, target, multiple)
  end

  return "Неизвестное действие: " .. action
end

local function update_status()
  jarvis.status(#parse_computers() > 0 and "Готов" or "Добавьте компьютер в настройках плагина")
end

return {
  init = function()
    update_status()
  end,

  configure = function()
    pending = nil
    update_status()
  end,

  command = command,

  tools = {
    {
      name = "pc_power",
      description = "Управление питанием компьютеров в локальной сети. action=status — проверить связь (всех или указанного компьютера); action=cancel — отменить запланированное выключение; action=shutdown — выключить ПК; action=restart — перезагрузить ПК. Если настроено несколько компьютеров, в параметре computer передайте имя нужного компьютера из настроек. Перед shutdown/restart обязательно спросите пользователя и только после явного «да» вызовите инструмент с confirm=true.",
      parameters = {
        type = "object",
        properties = {
          action = {
            type = "string",
            enum = { "status", "shutdown", "restart", "cancel" },
            description = "Действие",
          },
          computer = {
            type = "string",
            description = "Имя компьютера из настроек плагина (например, «Робот»). Обязательно, если настроено несколько компьютеров.",
          },
          confirm = {
            type = "boolean",
            description = "true только после явного подтверждения пользователя (для shutdown/restart)",
          },
        },
        required = { "action" },
      },
      handler = tool_pc_power,
    },
  },
}
