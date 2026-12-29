local function decode_store_table(key)
  local ok, value = pcall(jarvis.json.decode, setting(key))
  return ok and type(value) == "table" and value or {}
end

local function load_speaker_profiles()
  local profiles = {}
  for _, profile in ipairs(decode_store_table("speaker_profiles_json")) do
    if type(profile) == "table" and tostring(profile.id or "") ~= "" then
      profiles[#profiles + 1] = profile
    end
  end
  speaker_profiles = profiles
  return profiles
end

local function load_account_sessions()
  account_sessions = {}
  for _, account in ipairs(decode_store_table("accounts_json")) do
    if type(account) == "table" and type(account.token) == "string" and account.token ~= "" and tostring(account.uid or "") ~= "" then
      account_sessions[#account_sessions + 1] = account
    end
  end
  local legacy_token = setting("access_token")
  if #account_sessions == 0 and legacy_token ~= "" then
    account_sessions[1] = { token = legacy_token, uid = "", label = "Аккаунт Яндекса" }
  end
  load_speaker_profiles()
end

local function save_account_sessions()
  local ok, encoded = pcall(jarvis.json.encode, account_sessions)
  if not ok or type(encoded) ~= "string" then return false end
  local stored, result = pcall(jarvis.store.set, "accounts_json", encoded)
  return stored and result ~= false
end

local function save_speaker_profiles()
  local ok, encoded = pcall(jarvis.json.encode, speaker_profiles)
  if not ok or type(encoded) ~= "string" then return false end
  local stored, result = pcall(jarvis.store.set, "speaker_profiles_json", encoded)
  return stored and result ~= false
end

local legacy_ai_filter_default = nil

local function save_ai_filter_preferences()
  local ok, encoded = pcall(jarvis.json.encode, ai_filter_by_speaker)
  if not ok or type(encoded) ~= "string" then return false end
  local stored, result = pcall(jarvis.store.set, "skip_ai_by_speaker_json", encoded)
  return stored and result ~= false
end

local function load_ai_filter_preferences()
  ai_filter_by_speaker = {}
  local ok, saved = pcall(jarvis.json.decode, setting("skip_ai_by_speaker_json"))
  if ok and type(saved) == "table" then
    for speaker_id, enabled in pairs(saved) do
      if type(enabled) == "boolean" and tostring(speaker_id) ~= "" then
        ai_filter_by_speaker[tostring(speaker_id)] = enabled
      end
    end
  end

  local settings = type(jarvis.settings) == "table" and jarvis.settings or {}
  if type(settings.skip_ai_in_wave) == "boolean" then
    legacy_ai_filter_default = settings.skip_ai_in_wave
  else
    local old_value = jarvis.store.get("skip_ai_in_wave")
    if type(old_value) == "boolean" then legacy_ai_filter_default = old_value end
  end

  if legacy_ai_filter_default ~= nil and jarvis.store.get("skip_ai_profiles_migrated") ~= true then
    for _, profile in ipairs(speaker_profiles) do
      local speaker_id = tostring(profile.id or "")
      if speaker_id ~= "" and ai_filter_by_speaker[speaker_id] == nil then
        ai_filter_by_speaker[speaker_id] = legacy_ai_filter_default
      end
    end
    if #speaker_profiles > 0 then
      if save_ai_filter_preferences() then
        pcall(jarvis.store.set, "skip_ai_profiles_migrated", true)
        legacy_ai_filter_default = nil
      end
    end
  end
end

local function ai_filter_enabled_for(speaker_id)
  if speaker_id == nil then return false end
  return ai_filter_by_speaker[tostring(speaker_id)] == true
end

local function set_ai_filter_for_speaker(speaker_id, enabled)
  speaker_id = tostring(speaker_id or "")
  if speaker_id == "" then return false end
  local previous = ai_filter_by_speaker[speaker_id]
  ai_filter_by_speaker[speaker_id] = enabled == true
  if not save_ai_filter_preferences() then
    ai_filter_by_speaker[speaker_id] = previous
    return false
  end
  return true
end

local function find_account(uid)
  for _, account in ipairs(account_sessions) do
    if tostring(account.uid or "") == tostring(uid or "") then return account end
  end
  return nil
end

local function select_account_uid(uid)
  local account = find_account(uid)
  if not account or type(account.token) ~= "string" or account.token:match("%S") == nil then
    return nil, "Аккаунт Яндекса этого профиля больше не подключён."
  end
  request_access_token = account.token
  active_speaker_id = account.speaker_id and tostring(account.speaker_id) or nil
  return account
end

local function library_item_parts(value)
  local id = tostring(value or "")
  local uid = id:match("^ymsnr93%-dev%-profile:(%d+)$")
  if uid then return "profile", uid end
  uid = id:match("^ymsnr93%-dev%-liked:(%d+)$")
  if uid then return "liked", uid end
  uid = id:match("^ymsnr93%-dev%-wave:(%d+)$")
  if uid then return "wave", uid end
  local kind
  uid, kind = id:match("^ymsnr93%-dev%-playlist:(%d+):(%d+)$")
  if uid and kind then return "playlist", uid, kind end
  return nil, nil, nil
end

local function account_for_speaker(speaker_id)
  if not speaker_id then return nil end
  for _, account in ipairs(account_sessions) do
    if tostring(account.speaker_id or "") == tostring(speaker_id) then return account end
  end
  return nil
end

panel_label = function(value, limit)
  local text = tostring(value or "")
  local length = utf8.len(text)
  if length and length > limit then
    if limit <= 0 then return "" end
    local boundary = utf8.offset(text, limit)
    if boundary then return string.sub(text, 1, boundary - 1) .. "…" end
  end
  return text
end

binding_status_text = function()
  local rows = {}
  for _, account in ipairs(account_sessions) do
    if account.speaker_id then
      rows[#rows + 1] = "Персона: " .. tostring(account.speaker_name or "Пользователь") .. " → Яндекс аккаунт: " .. tostring(account.label or account.uid)
    end
  end
  return table.concat(rows, " · ")
end

local function remember_speaker(speaker)
  if type(speaker) ~= "table" then return true end
  load_speaker_profiles()
  if speaker.id == nil or tostring(speaker.id) == "" then return true end
  local speaker_id = tostring(speaker.id)
  local name = tostring(speaker.name or "Пользователь")
  for _, profile in ipairs(speaker_profiles) do
    if tostring(profile.id or "") == speaker_id then
      if profile.name ~= name then
        local previous_name = profile.name
        profile.name = name
        if not save_speaker_profiles() then
          profile.name = previous_name
          return false, "?? ??????? ???????? ??? ?????????? ??????? ? ????????? ???????."
        end
      end
      if ai_filter_by_speaker[speaker_id] == nil and legacy_ai_filter_default ~= nil then
        ai_filter_by_speaker[speaker_id] = legacy_ai_filter_default
        if save_ai_filter_preferences() then
          pcall(jarvis.store.set, "skip_ai_profiles_migrated", true)
          legacy_ai_filter_default = nil
        else
          ai_filter_by_speaker[speaker_id] = nil
        end
      end
      return true
    end
  end
  speaker_profiles[#speaker_profiles + 1] = { id = speaker_id, name = name }
  if not save_speaker_profiles() then
    table.remove(speaker_profiles)
    return false, "Не удалось сохранить голосовой профиль: хранилище плагина заполнено или недоступно."
  end
  if legacy_ai_filter_default ~= nil then
    ai_filter_by_speaker[speaker_id] = legacy_ai_filter_default
    if save_ai_filter_preferences() then
      pcall(jarvis.store.set, "skip_ai_profiles_migrated", true)
      legacy_ai_filter_default = nil
    else
      ai_filter_by_speaker[speaker_id] = nil
    end
  end
  return true
end

local function select_account(speaker, use_playback_account)
  local speaker_id = type(speaker) == "table" and speaker.id or nil
  active_speaker_id = speaker_id ~= nil and tostring(speaker_id) or nil
  if speaker_id then
    local remembered, remember_error = remember_speaker(speaker)
    if not remembered then return nil, remember_error end
    local account = account_for_speaker(speaker_id)
    if account then request_access_token = account.token; return account end
    if #account_sessions > 1 then
      request_access_token = ""
      return nil, "Для профиля «" .. tostring(speaker.name or "пользователь") .. "» не привязан аккаунт Яндекса. Откройте настройки плагина и привяжите его."
    end
  end
  if use_playback_account and playback_account_uid then
    local account = find_account(playback_account_uid)
    if account then request_access_token = account.token; return account end
  end
  local account = account_sessions[1]
  if account then request_access_token = account.token; return account end
  request_access_token = nil
  return nil, "Сначала подключите аккаунт Яндекса в настройках плагина."
end

-- Возвращает пустой массив, совместимый с JSON-кодированием YaJarvis
local function empty_array()
  return jarvis.json.decode(EMPTY_ARRAY_JSON)
end

-- Убирает пробелы и переводы строк по краям строки
local function trim(s)
  return tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")
end

-- Нормализует текст команды (предпочитает jarvis.norm для кириллицы, с fallback на lower)
local function norm_cmd(text)
  local raw = trim(text)
  if jarvis.norm then
    local ok, res = pcall(jarvis.norm, raw)
    if ok and type(res) == "string" then
      return trim(res):lower()
    end
  end
  return raw:lower()
end

local function account_name_forms(value)
  local normalized = norm_cmd(value)
  local forms = {}
  if normalized == "" then return forms end
  forms[normalized] = true
  -- Голосовые команды часто склоняют имя: «Аня» → «Аню», «Дима» → «Димы».
  for _, ending in ipairs({ "а", "я", "у", "ю", "ы", "и", "е" }) do
    if #normalized > #ending and normalized:sub(-#ending) == ending then
      forms[normalized:sub(1, #normalized - #ending)] = true
    end
  end
  return forms
end

local function find_account_by_name(name)
  local query_forms = account_name_forms(name)
  if next(query_forms) == nil then return nil, "Не указано имя аккаунта." end
  local exact, stemmed = {}, {}
  for _, account in ipairs(account_sessions) do
    local candidates = { account.speaker_name, account.label, tostring(account.uid or "") }
    local matched_exact, matched_stem = false, false
    for _, candidate in ipairs(candidates) do
      local normalized = norm_cmd(candidate)
      if normalized ~= "" then
        if query_forms[normalized] then matched_exact = true end
        local candidate_forms = account_name_forms(candidate)
        for form in pairs(query_forms) do
          if candidate_forms[form] then matched_stem = true; break end
        end
      end
    end
    if matched_exact then
      exact[#exact + 1] = account
    elseif matched_stem then
      stemmed[#stemmed + 1] = account
    end
  end
  local matches = #exact > 0 and exact or stemmed
  if #matches == 1 then return matches[1] end
  if #matches > 1 then
    local names = {}
    for _, account in ipairs(matches) do
      names[#names + 1] = tostring(account.label or account.uid or "Аккаунт Яндекса")
    end
    return nil, "Под это имя подходят несколько аккаунтов: " .. table.concat(names, ", ") .. ". Уточните имя."
  end
  return nil, "Не нашёл привязанный аккаунт для «" .. trim(name) .. "»."
end

local function make_account_default(account)
  local old_index
  for i, current in ipairs(account_sessions) do
    if current == account then old_index = i; break end
  end
  if not old_index then return false, "Аккаунт уже отключён." end
  if old_index > 1 then
    table.remove(account_sessions, old_index)
    table.insert(account_sessions, 1, account)
    if not save_account_sessions() then
      table.remove(account_sessions, 1)
      table.insert(account_sessions, old_index, account)
      return false, "Не удалось сохранить основной аккаунт."
    end
  end
  local stored, result = pcall(jarvis.store.set, "access_token", account.token)
  if not stored or result == false then
    if old_index > 1 then
      table.remove(account_sessions, 1)
      table.insert(account_sessions, old_index, account)
      save_account_sessions()
    end
    return false, "Не удалось сохранить основной аккаунт."
  end
  request_access_token = account.token
  update_plugin_status("Основной аккаунт: " .. tostring(account.label or account.uid or "Яндекс Музыка"))
  return true
end

-- Срезает опциональное обращение к ассистенту в начале фразы
local function strip_wake_prefix(q)
  return q:gsub("^алиса[,%s]+", ""):gsub("^джарвис[,%s]+", ""):gsub("^яндекс[,%s]+", "")
end

-- Читает строковую настройку из хранилища плагина
setting = function(key)
  local value = jarvis.store.get(key)
  if type(value) == "string" then
    return value
  end
  return ""
end

-- Маскирует токены и заголовки авторизации в сообщениях об ошибках сети
local function safe_network_error(value)
  local message = tostring(value or "неизвестная ошибка")
  message = message:gsub("OAuth%s+[%w%p]+", "OAuth [REDACTED]")
  message = message:gsub("Bearer%s+[%w%p]+", "Bearer [REDACTED]")
  message = message:gsub("access_token=[^&%s]+", "access_token=[REDACTED]")
  message = message:gsub("Cookie:%s*[^\r\n]+", "Cookie: [REDACTED]")
  if #message > 180 then message = message:sub(1, 180) .. "…" end
  return message
end

-- Универсальный HTTP-запрос к API Яндекс Музыки с обработкой ошибок и JSON-декодированием
-- ВАЖНО: имитируем веб-клиент (Chrome + music.yandex.ru), чтобы не получать рекламу
-- вместо аудиопотока на бесплатных аккаунтах. Мобильный X-Yandex-Music-Client убран.
