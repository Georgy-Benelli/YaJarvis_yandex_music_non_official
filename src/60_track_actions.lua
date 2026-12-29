local function ai_track_has_like(track_id)
  local _, err = load_liked_track_ids()
  if err then return nil end
  local wanted = tostring(track_id):match("^([^:]+)")
  return wanted and liked_cache[wanted] == true or false
end

-- Лайк имеет приоритет над любым способом обнаружения ИИ.
local function should_skip_ai(track, entry)
  if not wave_mode or not ai_filter_enabled_for(wave_speaker_id) or not is_ai_track(track) then return false end
  local liked = ai_track_has_like(entry.ID)
  if ai_debug then
    local label = tostring(entry.Title or track.title or "Трек"):gsub("[%c]", " "):sub(1, 120)
    local reason = liked == true and "ИИ-трек сохранён: есть лайк" or
      (liked == nil and "ИИ-трек сохранён: не удалось проверить лайк" or "Пропущен ИИ-трек: лайка нет")
    ai_log(reason .. " | " .. label .. " | ID=" .. tostring(entry.ID))
  end
  return liked == false
end

-- Ставит лайк, снимает лайк или ставит дизлайк треку
local function set_track_reaction(track_id, action)
  local id = tostring(track_id or ""):match("^([^:]+)")
  id = id and id:match("^%d+$") or ""
  if id == "" then return nil, "Не указан корректный ID трека." end

  local uid, uid_err = account_uid()
  if not uid then return nil, uid_err end

  local enc_uid = jarvis.urlencode(uid)
  local enc_id = jarvis.urlencode(id)

  if action == "like" then
    local _, err = request_json(
      "/users/" .. enc_uid .. "/likes/tracks/add-multiple",
      ACCOUNT_BASE,
      "POST",
      "track-ids=" .. enc_id,
      "application/x-www-form-urlencoded"
    )
    if err then
      _, err = request_json("/users/" .. enc_uid .. "/likes/tracks/add?track-ids=" .. enc_id, ACCOUNT_BASE, "POST")
      if err then return nil, err end
    end
    update_liked_cache_for_account(uid, id, true)
    send_wave_feedback("like", id)
    return "Лайк поставлен.", nil
  elseif action == "unlike" then
    local _, err = request_json("/users/" .. enc_uid .. "/likes/tracks/" .. enc_id, ACCOUNT_BASE, "DELETE")
    if err then
      _, err = request_json("/users/" .. enc_uid .. "/likes/tracks/" .. enc_id .. "/remove", ACCOUNT_BASE, "POST")
      if err then return nil, err end
    end
    update_liked_cache_for_account(uid, id, false)
    return "Лайк убран.", nil
  elseif action == "dislike" then
    local _, err = request_json(
      "/users/" .. enc_uid .. "/dislikes/tracks/add-multiple",
      ACCOUNT_BASE,
      "POST",
      "track-ids=" .. enc_id,
      "application/x-www-form-urlencoded"
    )
    if err then
      _, err = request_json("/users/" .. enc_uid .. "/dislikes/tracks/add?track-ids=" .. enc_id, ACCOUNT_BASE, "POST")
      if err then return nil, err end
    end
    update_liked_cache_for_account(uid, id, false)
    send_wave_feedback("dislike", id)
    return "Дизлайк поставлен.", nil
  end

  return nil, "Неизвестное действие."
end

-- Извлекает значение XML-тега (запасной парсер для download-info)
local function xml_value(body, tag)
  return body:match("<" .. tag .. ">%s*(.-)%s*</" .. tag .. ">")
end

-- Загружает полные метаданные трека по его ID
local function playlist_track_by_id(track_id)
  local data, err = get_json("/tracks/" .. jarvis.urlencode(tostring(track_id)), ACCOUNT_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  if type(result) == "table" and type(result[1]) == "table" then result = result[1] end
  if type(result) == "table" and type(result.track) == "table" then result = result.track end
  if type(result) ~= "table" or result.id == nil then
    return nil, "Яндекс не вернул данные трека."
  end
  return result, nil
end

-- Формирует подписанный URL MP3-потока.
-- ВАЖНО: запрос к download-info идёт как веб-клиент (from=web-main + external-domain +
-- overloading=false), чтобы Яндекс не подменял трек рекламным фрагментом.
-- Если force_yandex == true — игнорируем FkCensorData и идём в Яндекс (используется для отката).
-- Возвращает: url, err, source ("fck" | "yandex").
local capture_stream_diagnostic
