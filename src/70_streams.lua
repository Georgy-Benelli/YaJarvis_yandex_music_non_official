local last_download_info = "Нет данных."
local last_mp3_info = "Нет данных."
local function resolve_stream_url(track_id, force_yandex)
  -- 1. Проверяем, есть ли замена без цензуры в базе FkCensorData (если не форсим Яндекс).
  if not force_yandex then
    local alt_url = fck_censor_url_for(track_id)
    if alt_url then
      dev_log("FkCensor: кандидат на замену ID=" .. tostring(track_id) .. " url=" .. tostring(alt_url))
      local ok_head, resp = pcall(jarvis.fetch, alt_url, { method = "HEAD", timeout_ms = 5000 })
      if ok_head and type(resp) == "table" and resp.ok then
        dev_log("FkCensor: HEAD OK, играем замену ID=" .. tostring(track_id))
        stream_diag = "ID=" .. tostring(track_id) .. " | FkCensorData: замена найдена, HEAD OK"
        return alt_url, nil, "fck"
      end
      dev_log("FkCensor: HEAD не прошёл (ok=" .. tostring(ok_head) ..
        ", status=" .. tostring(type(resp) == "table" and resp.status or "nil") ..
        "), fallback на Яндекс ID=" .. tostring(track_id))
      ai_log("FkCensorData: замена недоступна, fallback на Яндекс, ID=" .. tostring(track_id))
    else
      dev_log("FkCensor: замены нет, идём в Яндекс ID=" .. tostring(track_id))
    end
  else
    dev_log("FkCensor: force_yandex=true, идём в Яндекс ID=" .. tostring(track_id))
  end

  -- 2. Оригинальный путь Яндекса (fallback и основной, если замены нет).
  local query = "?from=web-main&external-domain=music.yandex.ru&overloading=false"
  local data, err = get_json(
    "/tracks/" .. jarvis.urlencode(tostring(track_id)) .. "/download-info" .. query,
    ACCOUNT_BASE
  )
  last_download_info = "Нет данных."
  last_mp3_info = "Нет данных."
  if err then return nil, err, "yandex" end
  if capture_stream_diagnostic then pcall(capture_stream_diagnostic, data) end
  local result = type(data.result) == "table" and data.result or data
  if type(result) ~= "table" then return nil, "Яндекс не вернул варианты аудиопотока.", "yandex" end

  local best, best_bitrate = nil, -1
  stream_diag = "ID=" .. tostring(track_id) .. " | вариантов: " .. tostring(#result)
  for i = 1, #result do
    local item = result[i]
    if type(item) == "table" and item.codec == "mp3" and type(item.downloadInfoUrl) == "string" and
      item.downloadInfoUrl:match("^https://") then
      local bitrate = tonumber(item.bitrateInKbps) or 0
      if bitrate > best_bitrate then
        best, best_bitrate = item, bitrate
      end
    end
  end
  if not best then
    return nil, "Яндекс не предоставил MP3-поток для этого трека в подключённом аккаунте.", "yandex"
  end

  local separator = best.downloadInfoUrl:find("?", 1, true) and "&" or "?"
  local ok_request, response = pcall(jarvis.fetch, best.downloadInfoUrl .. separator .. "format=json", { timeout_ms = 7000 })
  if not ok_request then
    last_mp3_info = "Ошибка запроса параметров MP3."
    return nil, "Не удалось получить параметры аудиопотока Яндекса.", "yandex"
  end
  last_mp3_info = "HTTP " .. tostring(response.status)
  if not response.ok then
    return nil, "Яндекс вернул HTTP " .. tostring(response.status) .. " при запросе аудиопотока.", "yandex"
  end

  local host, path, timestamp, secret
  local body = tostring(response.body or "")
  local format = body:match("^%s*{") and "JSON" or (body:match("^%s*<") and "XML" or "неизвестный")
  last_mp3_info = last_mp3_info .. " | формат: " .. format .. " | размер ответа: " .. #body .. " байт"
  if body:sub(1, 1) == "{" then
    local ok_json, info = pcall(jarvis.json.decode, body)
    if ok_json and type(info) == "table" then
      host, path, timestamp, secret = info.host, info.path, info.ts, info.s
    end
  end
  if type(host) ~= "string" then
    host = xml_value(body, "host")
    path = xml_value(body, "path")
    timestamp = xml_value(body, "ts")
    secret = xml_value(body, "s")
  end
  if type(host) ~= "string" or type(path) ~= "string" or type(timestamp) ~= "string" or type(secret) ~= "string" then
    return nil, "Яндекс вернул некорректные параметры аудиопотока.", "yandex"
  end
  host = trim(host)
  path = trim(path):gsub("^/+", "")
  timestamp = trim(timestamp)
  secret = trim(secret)
  if host == "" or path == "" or timestamp == "" or secret == "" or host:find("[/@]", 1) then
    return nil, "Яндекс вернул некорректные параметры аудиопотока.", "yandex"
  end

  path = path:gsub("service%-10%-track", "web-main")

  local safe_host = host:match("^[%w%.%-]+$") and host:sub(1, 120) or "[скрыт]"
  last_mp3_info = last_mp3_info .. " | host: " .. safe_host ..
    " | path: " .. #path .. " байт" ..
    " | ts: " .. (timestamp:match("^%d+$") and "число" or "строка") ..
    " | s: присутствует (" .. #secret .. " байт)" ..
    " | маршрут: /get-mp3/[скрыто]"
  local headers = response.headers
  if type(headers) == "table" then
    for k, v in pairs(headers) do
      local name = tostring(k):lower()
      if name == "content-type" and type(v) == "string" then
        local mime = v:match("^[%w%.%+%-]+/[%w%.%+%-]+")
        if mime then last_mp3_info = last_mp3_info .. " | Content-Type: " .. mime end
      elseif name == "content-length" and tostring(v):match("^%d+$") then
        last_mp3_info = last_mp3_info .. " | Content-Length: " .. tostring(v)
      end
    end
  else
    last_mp3_info = last_mp3_info .. " | заголовки SDK недоступны"
  end
  stream_diag = stream_diag .. " | MP3 " .. tostring(best_bitrate) .. " кбит/с | сервер: " .. host
  local signature = jarvis.md5(DOWNLOAD_SALT .. path .. secret)
  return "https://" .. host .. "/get-mp3/" .. signature .. "/" .. timestamp .. "/" .. path, nil, "yandex"
end

-- Диагностика по запросу: сохраняем структуру JSON, но не секреты.
local function diag_host(url)
  local host = type(url) == "string" and url:match("^https?://([%w%.%-]+)")
  return host or "недоступно"
end
local function diag_redact(value, key, depth)
  if depth > 12 then return "[ограничение глубины]" end
  local k = tostring(key or ""):lower()
  if k:find("token", 1, true) or k:find("secret", 1, true) or k:find("cookie", 1, true)
    or k:find("auth", 1, true) or k:find("signature", 1, true) or k == "s" or k == "path"
    or k:find("uid", 1, true) or k:find("session", 1, true) or k:find("key", 1, true)
    or k:find("id", 1, true) and k ~= "bitrateinkbps" then return "[скрыто]" end
  if type(value) == "table" then
    local out = {}
    for child, v in pairs(value) do out[child] = diag_redact(v, child, depth + 1) end
    return out
  end
  if type(value) == "string" then
    if value:match("^https?://") then return diag_host(value) .. " [путь скрыт]" end
    if k == "codec" or k == "quality" or k == "transport" then
      if #value <= 32 and value:match("^[%w_%-]+$") then return value end
    end
    return "[строка скрыта]"
  end
  return value
end

-- Сохраняем только короткий обезличенный снимок последнего ответа.
capture_stream_diagnostic = function(data)
  local encoded = jarvis.json.encode(diag_redact(data, nil, 0))
  if type(encoded) == "string" and #encoded <= 900 then
    last_download_info = encoded
  else
    last_download_info = "Ответ превышает лимит 900 байт."
  end
end

-- Добавляет трек в стек истории (избегая подряд идущих дублей)
local function push_history(item)
  if type(item) ~= "table" or not item.ID or item.ID == "" then return end
  local last = playback_history[#playback_history]
  if last and last.ID == item.ID then return end
  playback_history[#playback_history + 1] = item
  if #playback_history > 50 then
    table.remove(playback_history, 1)
  end
end

-- Запускает воспроизведение конкретного трека через jarvis.audio.play и сохраняет generation.
-- Если поток пришёл из FkCensorData и jarvis.audio.play упал — автоматический откат на Яндекс.
