-- Питание ПК: выключение/перезагрузка компьютера в локальной сети.
-- Связка с сервисом jarvis-pc-power на ПК (Node.js, порт 8765, токен в заголовке X-Token).
-- Голосовые команды работают без LLM (режим «Только команды» или «Свой пайплайн»).

local PENDING_TTL_MS = 45000
local pending = nil -- { action = "shutdown" | "restart", expires = <ms> }

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function base_url()
  local u = trim(jarvis.settings.pc_url)
  u = u:gsub("/+$", "")
  if u == "" then u = "http://192.168.0.135:8765" end
  return u
end

local function token()
  return trim(jarvis.settings.token)
end

local function configured()
  return base_url() ~= "" and token() ~= ""
end

-- Вызов сервиса на ПК. Возвращает (data, nil) или (nil, error_text).
local function call(action, method)
  if not configured() then
    return nil, "не указан адрес или токен сервиса на ПК"
  end
  local url = base_url() .. "/" .. action
  local ok, resp = pcall(jarvis.fetch, url, {
    method = method or "GET",
    headers = {
      ["X-Token"] = token(),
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
  local status = type(resp) == "table" and resp.status or "?"
  return nil, msg or ("HTTP " .. tostring(status))
end

local function execute(action)
  local data, err = call(action, "POST")
  if not data then
    return "Не удалось связаться с компьютером: " .. tostring(err)
  end
  if data.dryRun then
    return "Проверка: команда отправлена, но на компьютере включён тестовый режим."
  end
  local delay = tonumber(data.delaySec) or 5
  if action == "shutdown" then
    return "Выключаю компьютер через " .. tostring(delay) .. " секунд."
  end
  return "Перезагружаю компьютер через " .. tostring(delay) .. " секунд."
end

local function cancel_shutdown()
  local data, err = call("abort", "POST")
  if not data then
    return "Не удалось связаться с компьютером: " .. tostring(err)
  end
  if data.dryRun then
    return "Тестовый режим: отмена проверена."
  end
  if data.aborted then
    return "Отменил выключение компьютера."
  end
  return "Выключение компьютера не запланировано."
end

local function status()
  local data, err = call("ping", "GET")
  if not data then
    return "Компьютер не отвечает: " .. tostring(err)
  end
  if data.dryRun then
    return "Компьютер на связи. Включён тестовый режим."
  end
  return "Компьютер на связи."
end

local function norm(text)
  local t = tostring(text or ""):lower():gsub("ё", "е")
  t = t:gsub("[%.,%!%?;:%(%).%\"']", ""):gsub("%s+", " ")
  return trim(t)
end

local function has_pc(t)
  if t:find("комп", 1, true) or t:find("системник", 1, true) then return true end
  if t:find("windows", 1, true) or t:find("виндовс", 1, true) or t:find("винду", 1, true) then return true end
  if t:match("%f[%a]пк%f[%A]") then return true end
  return false
end

local function is_shutdown(t)
  if not has_pc(t) then return false end
  return t:find("выключ", 1, true) ~= nil
    or t:find("отключ", 1, true) ~= nil
    or t:find("заверши", 1, true) ~= nil
    or t:find("выруби", 1, true) ~= nil
    or t:find("погаси", 1, true) ~= nil
end

local function is_restart(t)
  if not has_pc(t) then return false end
  return t:find("перезагруз", 1, true) ~= nil
    or t:find("перезапуст", 1, true) ~= nil
    or t:find("ребут", 1, true) ~= nil
end

local function is_status(t)
  if not has_pc(t) then return false end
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
      pending = nil
      return execute(action)
    end
  end

  if is_cancel(t) then
    if t:find("отмен", 1, true) and (has_pc(t) or t:find("выключ", 1, true) or t:find("перезагруз", 1, true)) then
      return cancel_shutdown()
    end
    if has_pc(t) then
      return "Хорошо, не выключаю компьютер."
    end
    return nil
  end

  if is_status(t) then
    return status()
  end

  if is_restart(t) then
    pending = { action = "restart", expires = now + PENDING_TTL_MS }
    return "Точно перезагрузить компьютер? Скажите «подтверждаю» или «отмена»."
  end

  if is_shutdown(t) then
    pending = { action = "shutdown", expires = now + PENDING_TTL_MS }
    return "Точно выключить компьютер? Скажите «подтверждаю» или «отмена»."
  end

  return nil
end

local function tool_pc_power(args)
  local action = tostring((args and args.action) or "")
  if action == "status" then
    return status()
  end
  if action == "cancel" then
    return cancel_shutdown()
  end
  if action == "shutdown" or action == "restart" then
    if not (args and args.confirm == true) then
      return "Нужно подтверждение пользователя. Спросите «Точно выключить компьютер?» и после явного «да» вызовите снова с confirm=true."
    end
    return execute(action)
  end
  return "Неизвестное действие: " .. action
end

return {
  init = function()
    jarvis.status(configured() and "Готов" or "Укажите адрес и токен сервиса на ПК")
  end,

  configure = function(settings)
    pending = nil
    local ok = trim(settings and settings.token or "") ~= ""
    jarvis.status(ok and "Готов" or "Укажите адрес и токен сервиса на ПК")
  end,

  command = command,

  tools = {
    {
      name = "pc_power",
      description = "Управление питанием компьютера в локальной сети. action=status — проверить связь; action=cancel — отменить запланированное выключение; action=shutdown — выключить ПК; action=restart — перезагрузить ПК. Перед shutdown/restart обязательно спросите пользователя и только после явного «да» вызовите инструмент с confirm=true.",
      parameters = {
        type = "object",
        properties = {
          action = {
            type = "string",
            enum = { "status", "shutdown", "restart", "cancel" },
            description = "Действие",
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
