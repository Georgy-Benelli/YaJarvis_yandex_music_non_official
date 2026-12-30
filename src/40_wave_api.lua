local function send_wave_feedback(feedback_type, track_id, total_played_sec, batch_id)
  if not wave_mode then return end
  local path = "/rotor/station/" .. WAVE_STATION .. "/feedback"
  local query = ""
  local feedback_batch_id = batch_id or wave_batch_id
  if feedback_batch_id and feedback_batch_id ~= "" then
    query = "?batch-id=" .. jarvis.urlencode(tostring(feedback_batch_id))
  end
  local event = { type = tostring(feedback_type) }
  if track_id and tostring(track_id) ~= "" then
    event.trackId = tostring(track_id)
  end
  if feedback_type == "radioStarted" then
    event.from = "mobile-radio-" .. WAVE_STATION:gsub(":", "-")
  elseif total_played_sec ~= nil and tonumber(total_played_sec) and tonumber(total_played_sec) > 0 then
    event.totalPlayedSeconds = math.max(0, tonumber(total_played_sec))
  end
  local _, err = request_json(path .. query, API_BASE, "POST", jarvis.json.encode(event), "application/json")
  if err then dev_log("Wave feedback " .. tostring(feedback_type) .. " failed: " .. tostring(err)) end
end

-- Отсеивает уже виденные треки (с безопасным fallback, если батч целиком из повторов)
local function filter_unseen_wave_items(items, allow_seen_fallback)
  if type(items) ~= "table" then return {} end
  local fresh, seen_fallback = {}, {}
  local batch_seen = {}
  for i = 1, #items do
    local item = items[i]
    local id = item and tostring(item.ID or "") or ""
    if id ~= "" and not batch_seen[id] then
      batch_seen[id] = true
      if not wave_seen_ids[id] and not wave_session_seen[id] then
        fresh[#fresh + 1] = item
      elseif allow_seen_fallback then
        seen_fallback[#seen_fallback + 1] = item
      end
    end
  end
  if #fresh > 0 then return fresh end
  return allow_seen_fallback and seen_fallback or {}
end

-- Запрашивает следующую порцию треков для «Моей волны» с фильтрацией повторов
local function fetch_wave_batch(last_track_id, opts)
  opts = type(opts) == "table" and opts or {}
  local path = "/rotor/station/" .. WAVE_STATION .. "/tracks"
  if last_track_id and tostring(last_track_id) ~= "" then
    path = path .. "?queue=" .. jarvis.urlencode(tostring(last_track_id))
  else
    path = path .. "?settings2=true"
  end
  local data, err = get_json(path, API_BASE)
  if err then return nil, err end
  local result = type(data.result) == "table" and data.result or data
  local batch_id = result.batchId
  local seq = type(result.sequence) == "table" and result.sequence or {}
  local items = {}
  for i = 1, #seq do
    local entry = seq[i]
    local track = type(entry) == "table" and entry.track or nil
    local item = build_track_item(track)
    if item then
      item.WaveBatchId = batch_id
      items[#items + 1] = item
    end
  end
  if #items == 0 then
    return nil, "Яндекс не вернул треки для «Моей волны»."
  end
  if opts.filter_seen ~= false then
    local filtered = filter_unseen_wave_items(items, opts.allow_seen_fallback == true)
    if #filtered > 0 then
      items = filtered
    elseif opts.allow_seen_fallback ~= true then
      return {}, nil, batch_id
    end
  end
  return items, nil, batch_id
end

-- Запрашивает список плейлистов текущего пользователя
