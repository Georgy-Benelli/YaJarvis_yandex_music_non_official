-- Синхронизация с приложением Яндекс Музыки. Источник аудио выбирает SNR93.
ynison = (function()
  local APP_VERSION = "1.4.11"
  local session =
    { state = "idle", retry = 0, failures = 0, applied = 0, skipped = 0, frames = 0, updates = 0, loads = 0 }
  local now, json = jarvis.now, jarvis.json

  local function str(x) return (type(x) == "string" or type(x) == "number") and tostring(x) or "" end

  local function obj(t) return type(t) == "table" and t or {} end

  local function num(x) return tonumber(str(x)) or 0 end

  local function digits(x) return #x <= 22 and x:match("^%d+$") ~= nil end

  local function hex(n)
    local s = ""
    for _ = 1, n do
      s = s .. string.format("%04x", jarvis.random(0, 65535))
    end
    return s
  end

  local function uuid()
    return hex(2)
      .. "-"
      .. hex(1)
      .. "-4"
      .. hex(1):sub(2)
      .. "-"
      .. string.format("%x", jarvis.random(8, 11))
      .. hex(1):sub(2)
      .. "-"
      .. hex(3)
  end

  local function title()
    local name = trim(jarvis.settings.ynison_name)
    return name ~= "" and #name <= 96 and name or "YaJarvis"
  end

  local function account()
    if current_track and playback_access_token then
      for _, a in ipairs(account_sessions) do
        if a.token == playback_access_token then return a.token end
      end
      return nil
    end
    return account_sessions[1] and account_sessions[1].token
  end

  local function enabled() return jarvis.settings.ynison_enabled == true end

  -- Перенаправление приходит от сервера. Проверяем адрес до отправки OAuth-заголовка.
  local function valid_host(host)
    if type(host) ~= "string" or #host > 253 then return false end
    host = host:gsub(":443$", "")
    if not (host:match("%.music%.yandex%.ru$") or host:match("%.music%.yandex%.net$")) then return false end
    if host:sub(1, 1) == "." or host:find("..", 1, true) then return false end
    for part in host:gmatch("[^.]+") do
      if #part > 63 or not part:match("^[a-zA-Z0-9%-]+$") then return false end
    end
    return true
  end

  local function snapshot()
    if not current_track then return { track = "", paused = true, pos = 0, dur = 0, generation = 0 } end
    local audio = not is_paused and jarvis.audio.state()
    if audio and not audio_generation_matches(audio) then
      return { track = "", paused = true, pos = 0, dur = 0, generation = 0 }
    end
    local pos = is_paused and paused_position or audio.pos
    local phone = not wave_mode and session.phone_queue == playback_queue
    local prev = playback_history[#playback_history] or (phone and playback_queue[playback_index - 1])
    local data = {
      track = str(current_track.ID),
      album = str(current_track.AlbumId),
      prev = str(prev and prev.ID),
      paused = is_paused,
      generation = active_generation,
      pos = math.floor(math.max(0, num(pos)) * 1000),
      dur = math.floor(math.max(0, num(current_track.Duration)) * 1000),
      kind = phone and session.kind or nil,
      entity = phone and session.entity or nil,
      items = {},
      albums = {},
    }
    if prev then data.albums[data.prev] = str(prev.AlbumId) end
    for i = playback_index + 1, math.min(playback_index + 10, #playback_queue) do
      local item = playback_queue[i]
      local id = str(item.ID)
      if digits(id) and id ~= data.track and (not wave_mode or not wave_seen_ids[id]) then
        data.items[#data.items + 1] = id
        data.albums[id] = str(item.AlbumId)
      end
    end
    data.key = table.concat(
      { data.kind or "", data.entity or "", data.prev, data.track, table.concat(data.items, ",") },
      "/"
    )
    return data
  end

  -- Передаём только идентификаторы очереди и позицию, без ссылок на потоки.
  local function state(player)
    local from = ({ PLAYLIST = "user-playlist", ALBUM = "user-album", VARIOUS = "user-track" })[player.kind]
      or "user-onyourwave"
    local list = empty_array()

    local function add(id, album)
      local t = { playableId = id, playableType = "TRACK", from = from }
      if digits(album or "") then t.albumIdOptional = album end
      list[#list + 1] = t
    end
    local idx = -1
    if player.track ~= "" then
      for _, id in ipairs(player.past or {}) do
        add(id)
      end
      if digits(player.prev) and player.prev ~= player.track then
        add(player.prev, player.albums[player.prev])
      end
      idx = #list
      add(player.track, player.album)
      for _, id in ipairs(player.items) do
        add(id, player.albums[id])
      end
    end
    local v = { deviceId = session.id, version = "0", timestampMs = "0" }
    if idx >= 0 then
      v.version = tostring(jarvis.random(1, 999999999999999999))
      v.timestampMs = tostring(now())
    end
    return {
      playerQueue = {
        entityType = player.kind or "VARIOUS",
        entityId = player.entity or "",
        fromOptional = from,
        entityContext = "BASED_ON_ENTITY_BY_DEFAULT",
        currentPlayableIndex = idx,
        playableList = list,
        options = { repeatMode = "NONE" },
        version = v,
      },
      status = {
        progressMs = tostring(math.min(player.pos, player.dur)),
        durationMs = tostring(player.dur),
        paused = player.paused,
        playbackSpeed = 1.0,
        version = v,
      },
    }
  end

  local function send(op, data, action, claim)
    local msg = {
      [op] = data,
      rid = uuid(),
      playerActionTimestampMs = action and tostring(now()) or "0",
      activityInterceptionType = claim and "INTERCEPT_IF_NO_ONE_ACTIVE" or "DO_NOT_INTERCEPT_BY_DEFAULT",
    }
    assert(jarvis.ws.send(session.socket, json.encode(msg)))
  end

  local function publish(player, claim)
    local s = state(player)
    send("updatePlayerState", { playerState = s }, true, claim)
    session.updates = session.updates + 1
    session.ack = false
    session.ack_ms = nil
    session.awaiting = s.playerQueue.version.version
    session.advertised = player.track
    session.write_at = now()
  end

  local function contains(list, id)
    for _, v in ipairs(list or {}) do
      if v == id then return true end
    end
    return false
  end

  local function remember(player, old)
    player.past = {}
    if player.track == "" or old.track == "" or old.kind ~= player.kind or old.entity ~= player.entity then
      return
    end
    if player.track == old.track and player.prev == old.prev then
      player.past = old.past or {}
    elseif player.prev == old.track and contains(old.items, player.track) then
      player.past = old.past or {}
      if digits(old.prev) and old.prev ~= old.track then player.past[#player.past + 1] = old.prev end
      if #player.past > 12 then table.remove(player.past, 1) end
    elseif player.track == old.prev and old.past and old.past[#old.past] == player.prev then
      player.past = old.past
      table.remove(player.past)
    end
  end

  -- При обычном обновлении позиции сохраняем ревизию очереди. Иначе телефон заново загружает трек.
  local function sync(player, remote)
    local old = session.last
    remember(player, old)
    local t = now()
    if player.track ~= old.track then
      session.repair = nil
      session.repairs = 0
    end
    if player.track == "" then
      if session.active and old.track ~= "" then
        old.paused = true
        publish(old, false)
        send("updateActiveDevice", {}, false, false)
      end
      session.advertised = nil
    else
      local claim = not player.paused
        and (old.track == "" or old.paused or player.track ~= old.track)
        and not remote
      local changed = player.key ~= old.key
      local transition = changed or player.paused ~= old.paused or player.generation ~= old.generation
      local repair = session.repair
        and t >= session.repair
        and not player.paused
        and not transition
        and t >= (session.busy_until or 0)
      local seek = player.paused and old.paused and math.abs(player.pos - old.pos) > 3000
      if
        (transition or repair or seek or (not player.paused and t - session.write_at >= 25000))
        and (session.active or claim)
      then
        if changed or not session.advertised or not session.active or repair then
          publish(player, claim and not session.active)
          if repair then
            session.repairs = session.repairs + 1
            session.repair = nil
          end
        else
          send("updatePlayingStatus", { playingStatus = state(player).status }, false, false)
          session.write_at = t
        end
      end
    end
    session.last = player
  end

  local function track_id(item)
    item = obj(item)
    local k = str(item.playableType)
    if k ~= "" and k ~= "1" and k ~= "TRACK" then return nil end
    local id = str(item.playableId)
    if digits(id) then return id end
    local a, b = id:match("^(%d+):(%d+)$")
    if a and digits(a) and digits(b) then return a end
  end

  local function external(v)
    local id = str(v.deviceId)
    return id ~= "" and id ~= session.id and not id:match("^server%-")
  end

  -- Для большой очереди берём окно вокруг выбранной позиции в порядке воспроизведения.
  local function incoming(q, idx)
    local items = obj(q.playableList)
    if not track_id(items[idx]) then return end
    local order = obj(obj(q.shuffleOptional).playableIndices)
    local at, shuffled = idx, #order > 0
    if shuffled then
      if #order ~= #items then return end
      local used = {}
      for i, n in ipairs(order) do
        local j = math.tointeger(str(n))
        if not j or j < 0 or j >= #items or used[j] then return end
        used[j] = true
        if j + 1 == idx then at = i end
      end
    end
    local first = math.min(math.max(1, at - 32), math.max(1, #items - 511))
    local ids, selected = {}
    for i = first, math.min(#items, first + 511) do
      local id = track_id(items[shuffled and num(order[i]) + 1 or i])
      if id then
        ids[#ids + 1] = id
        if i == at then selected = #ids end
      end
    end
    if selected then return ids, selected, shuffled end
  end

  local function load_phone(cmd)
    local q = {}
    for i, id in ipairs(cmd.ids) do
      q[i] = { kind = "track", ID = id, Title = "", Duration = 0, Author = "" }
    end
    local t = playlist_track_by_id(cmd.target)
    if not t or t.available == false or str(t.id):match("^([^:]+)") ~= cmd.target then return false end
    local pos = cmd.pos
    if pos >= num(t.durationMs) then pos = 0 end
    local old = wave_mode
    wave_mode = false
    local ok, msg = pcall(play_track, t, pos / 1000, { skip_history = true })
    if not ok or not msg then
      wave_mode = old
      return false
    end
    wave_last_track_id, wave_batch_id, wave_speaker_id, wave_session_seen = nil, nil, nil, {}
    q[cmd.index] = current_track
    playback_queue, playback_index, played_set, shuffle_enabled = q, cmd.index, { [cmd.index] = true }, false
    playback_history = {}
    session.phone_queue, session.kind, session.entity = q, cmd.kind, cmd.entity
    session.expand = cmd.kind == "PLAYLIST" and not cmd.shuffled
    session.loads = session.loads + 1
    return true
  end

  -- Дополняем плейлист из каталога, только если полученная последовательность встречается один раз.
  local function expand()
    session.expand = false
    if session.phone_queue ~= playback_queue or wave_mode then return end
    local owner, kind = playlist_id_parts(session.entity)
    if not owner then return end
    local full = playlist_items(owner, kind)
    if not full or #full <= #playback_queue then return end
    local offset
    for first = 1, #full - #playback_queue + 1 do
      if full[first].ID == playback_queue[1].ID then
        local matches = true
        for j, e in ipairs(playback_queue) do
          if full[first + j - 1].ID ~= e.ID then
            matches = false
            break
          end
        end
        if matches then
          if offset then return end
          offset = first - 1
        end
      end
    end
    if not offset then return end
    playback_index = playback_index + offset
    full[playback_index] = current_track
    playback_queue, session.phone_queue = full, full
    played_set = { [playback_index] = true }
  end

  local function pause(pos)
    if not is_paused then
      paused_position = tonumber(jarvis.audio.state().pos) or 0
      is_paused = true
      jarvis.audio.stop()
      pcm_released = true
    end
    if pos then paused_position = pos end
    return true
  end

  local function apply(c, player)
    if advancing_queue or player.generation ~= (active_generation or 0) then return false end
    if c.op == "load" then return load_phone(c) end
    if not current_track then return false end
    if c.op == "pause" then return pause() end
    if c.op == "resume" or c.op == "seek" then
      local pos = paused_position
      if c.op == "seek" and player.dur > 0 then
        pos = math.max(0, math.min(c.pos, player.dur - 250)) / 1000
        if is_paused then return pause(pos) end
      end
      local tr = playlist_track_by_id(current_track.ID)
      return tr and play_track(tr, pos, { skip_history = true }) ~= nil
    elseif c.op == "prev" then
      if not play_previous_track() then return false end
    elseif c.op == "select" then
      local idx
      for i = playback_index + 1, math.min(#playback_queue, playback_index + 10) do
        if playback_queue[i].ID == c.target then
          idx = i
          break
        end
      end
      if not idx or (wave_mode and wave_seen_ids[c.target]) then return false end
      if wave_mode then
        send_wave_feedback(
          "skip",
          current_track.RotorID or current_track.ID,
          player.pos / 1000,
          current_track.WaveBatchId
        )
        if not play_wave_non_ai(playback_queue, idx, nil) then return false end
      elseif not play_queue_index(playback_queue, idx, nil, nil) then
        return false
      end
    else
      return false
    end
    if c.paused then pause(0) end
    return true
  end

  local function command(m, player, wasActive, who, q, status, idx, target)
    if not session.active then
      if
        wasActive
        and who ~= ""
        and player.track ~= ""
        and not player.paused
        and session.advertised == player.track
      then
        return { op = "pause" }
      end
      return
    end
    if not target or type(status) ~= "table" then return end
    local queueVersion, statusVersion = obj(q.version), obj(status.version)
    local remoteQueue, remoteStatus = external(queueVersion), external(statusVersion)
    if not remoteQueue and not remoteStatus then return end
    local stamp = math.max(
      remoteQueue and num(queueVersion.timestampMs) or 0,
      remoteStatus and num(statusVersion.timestampMs) or 0
    )
    if wasActive and stamp > 0 and num(m.timestampMs) - stamp > 20000 then return end
    local kind, entity = str(q.entityType), str(q.entityId)
    if (kind == "PLAYLIST" or kind == "2") and playlist_id_parts(entity) then
      kind = "PLAYLIST"
    elseif (kind == "ALBUM" or kind == "3") and digits(entity) then
      kind = "ALBUM"
    else
      kind, entity = "VARIOUS", ""
    end
    local pos = math.max(0, math.min(86400000, num(status.progressMs)))
    local paused = status.paused == true
    if
      (remoteQueue and entity ~= "" and entity ~= player.entity)
      or (target ~= player.track and target ~= player.prev and not contains(player.items, target))
    then
      if
        paused or (not remoteQueue and wasActive and player.track ~= "" and not contains(player.past, target))
      then
        return
      end
      local ids, i, shuffled = incoming(q, idx)
      if ids then
        return {
          op = "load",
          target = target,
          ids = ids,
          index = i,
          shuffled = shuffled,
          pos = pos,
          kind = kind,
          entity = entity,
        }
      end
      return
    end
    if
      player.track == ""
      or session.advertised ~= player.track
      or not (wasActive or target == player.track)
    then
      return
    end
    if target ~= player.track then
      return { op = target == player.prev and "prev" or "select", target = target, paused = paused }
    end
    if not remoteStatus then return end
    if paused ~= player.paused then return { op = paused and "pause" or "resume", pos = pos } end
    if player.dur > 0 and math.abs(pos - player.pos) > 3000 then return { op = "seek", pos = pos } end
  end

  local function presence(devices)
    if type(devices) ~= "table" then return end
    session.remote, session.ios, session.player = false, "absent", "absent"
    for _, d in ipairs(devices) do
      local info = obj(d.info)
      local remote = obj(d.capabilities).canBeRemoteController == true
      if info.deviceId == session.id then
        session.player = d.isOffline and "offline" or "ready"
      elseif not d.isOffline then
        if remote then session.remote = true end
        if info.type == "IOS" or str(info.type) == "3" then session.ios = remote and "remote" or "online" end
      end
    end
  end

  -- Начальный снимок и повторные уведомления не должны запускать воспроизведение.
  local function receive(m)
    if type(m.devices) ~= "table" and type(m.playerState) ~= "table" then return end
    local first = session.state == "register"
    local player = snapshot()
    player.past = session.last and session.last.past or {}
    local wasActive, who = session.active, str(m.activeDeviceIdOptional)
    session.active = who == session.id
    session.frames = session.frames + 1
    presence(m.devices)
    local p = obj(m.playerState)
    local q, status = obj(p.playerQueue), p.status
    local idx = math.tointeger(str(q.currentPlayableIndex)) or (q.currentPlayableIndex == nil and 0 or -1)
    idx = idx + 1
    local target = track_id(obj(q.playableList)[idx])
    local rev = str(obj(q.version).version)
    local key = table.concat(
      { who, rev, str(obj(obj(status).version).version), target or "", tostring(obj(status).paused == true) },
      ":"
    )
    session.ack = session.active and player.track ~= "" and target == player.track
    if session.ack and session.awaiting == rev then
      session.ack_ms = now() - session.write_at
      session.awaiting = nil
    end
    local duplicate = key == session.seen
    session.seen = key
    if first then
      session.state, session.failures, session.last, session.write_at = "connected", 0, player, now()
      if not player.paused and (session.active or who == "" or obj(status).paused == true) then
        publish(player, true)
      end
      return
    end
    local c
    if not duplicate then c = command(m, player, wasActive, who, q, status, idx, target) end
    if c then
      session.busy_until, session.repair, session.op = now() + 5000, nil, c.op
      local prev = request_access_token
      request_access_token = session.token
      local ok, done = pcall(apply, c, player)
      request_access_token = prev
      if ok and done then
        session.applied = session.applied + 1
        local updated = snapshot()
        if updated.generation ~= player.generation then updated.pos = math.floor(paused_position * 1000) end
        sync(updated, true)
      else
        session.skipped = session.skipped + 1
      end
    elseif not wasActive and session.active and not session.advertised and player.track ~= "" then
      publish(player, false)
    elseif not session.active or player.paused or target == player.track then
      session.repair = nil
    elseif session.advertised and target and session.repairs < 2 and not session.repair then
      session.repair = now() + (session.repairs == 0 and 1500 or 6000)
    end
  end

  local function disconnect(reason, retry)
    local sid = session.socket
    session.socket, session.last, session.seen, session.awaiting, session.advertised, session.repair =
      nil, nil, nil, nil, nil, nil
    session.active, session.remote, session.ack, session.repairs = false, false, false, 0
    session.ios, session.player, session.ack_ms, session.busy_until = nil, nil, nil, nil
    session.state, session.retry = reason, 0
    if sid then pcall(jarvis.ws.close, sid) end
    if retry then
      session.failures = math.min(session.failures + 1, 6)
      session.retry = now() + math.min(60000, 1000 * 2 ^ session.failures)
      if session.failures <= 2 then jarvis.log("[SNR93 Ynison] " .. reason) end
    else
      session.failures, session.token = 0, nil
    end
  end

  -- В ответах встречаются и snake_case, и lowerCamelCase.
  local function normalize(o)
    if type(o) ~= "table" then return end
    local changes
    for k, v in pairs(o) do
      if type(k) == "string" and k:find("_", 1, true) then
        changes = changes or {}
        changes[#changes + 1] = k
      end
      normalize(v)
    end
    if not changes then return end
    for _, k in ipairs(changes) do
      local new = k:gsub("_(%l)", string.upper)
      if new ~= k then
        o[new], o[k] = o[k], nil
      end
    end
  end
  local event

  local function dial(host, redirect)
    if not valid_host(host) then return disconnect("host", true) end
    local headers = {
      ["Ynison-Device-Id"] = session.id,
      ["Ynison-Device-Info"] = json.encode({
        type = "1",
        app_name = "YaJarvis",
        app_version = APP_VERSION,
      }),
    }
    local path = "redirector.YnisonRedirectService/GetRedirectToYnison"
    if redirect then
      if type(redirect.redirectTicket) ~= "string" or redirect.redirectTicket == "" then
        return disconnect("ticket", true)
      end
      headers["Ynison-Redirect-Ticket"] = redirect.redirectTicket
      headers["Ynison-Session-Id"] = str(redirect.sessionId)
      path = "ynison_state.YnisonStateService/PutYnisonState"
    end
    session.state = redirect and "register" or "redirect"
    session.deadline = now() + 16000
    local sid = jarvis.ws.open("wss://" .. host .. "/" .. path, {
      headers = {
        Authorization = "OAuth " .. session.token,
        Origin = "https://music.yandex.ru",
        ["Sec-WebSocket-Protocol"] = "Bearer, v2, " .. jarvis.urlencode(json.encode(headers)),
      },
    }, event)
    session.socket = sid
  end

  local function handle(e)
    session.rx = now()
    if e.type == "open" and session.state == "register" then
      send("updateFullState", {
        isCurrentlyActive = false,
        playerState = state({ track = "", pos = 0, dur = 0, paused = true }),
        device = {
          info = {
            deviceId = session.id,
            type = "WEB",
            title = session.title,
            appName = "YaJarvis",
            appVersion = APP_VERSION,
          },
          capabilities = { canBePlayer = true, canBeRemoteController = false, volumeGranularity = 0 },
          volume = 1.0,
          volumeInfo = { volume = 1.0 },
        },
      }, false, false)
    elseif e.type == "error" or e.type == "close" then
      disconnect(session.state .. "_" .. (e.error or "closed") .. "_" .. str(e.status or e.code), true)
    elseif e.type == "text" or e.type == "binary" then
      local m = json.decode(e.data)
      if type(m) ~= "table" then return end
      normalize(m)
      if session.state == "redirect" then
        local sid = session.socket
        session.socket = nil
        jarvis.ws.close(sid)
        local sec = num(obj(m.keepAliveParams).keepAliveTimeSeconds)
        session.ping = 1000 * (sec > 0 and math.min(30, math.max(5, sec)) or 15)
        session.next_ping = now() + session.ping
        dial(m.host, m)
      else
        receive(m)
      end
    end
  end
  event = function(e)
    if e.id ~= session.socket then return end
    if not enabled() or account() ~= session.token or title() ~= session.title then
      return disconnect("changed", false)
    end
    if not pcall(handle, e) then disconnect("event_" .. e.type, true) end
  end

  local function tick()
    local access = account()
    if not access or access == "" then
      if session.state ~= "signed_out" then disconnect("signed_out", false) end
      return
    end
    if session.token ~= access or session.title ~= title() then
      disconnect("changed", false)
      session.token, session.title = access, title()
    end
    local t = now()
    if t < session.retry then return end
    if not session.socket then
      if not session.id then
        session.id = jarvis.store.get("ynison_device_id")
        if type(session.id) ~= "string" or #session.id ~= 32 or not session.id:match("^%x+$") then
          session.id = hex(8)
          jarvis.store.set("ynison_device_id", session.id)
        end
      end
      dial("ynison.music.yandex.ru")
    elseif session.state ~= "connected" then
      if t > session.deadline then disconnect("timeout", true) end
    else
      if t - session.rx > session.ping * 3 + 5000 then return disconnect("ping_timeout", true) end
      if t >= session.next_ping then
        assert(jarvis.ws.send(session.socket, "", "ping"))
        session.next_ping = t + session.ping
      end
      if session.phone_queue and session.phone_queue ~= playback_queue then
        session.phone_queue = nil
        session.expand = false
      end
      if session.expand then
        local prev = request_access_token
        request_access_token = access
        pcall(expand)
        request_access_token = prev
      end
      if current_track or session.last.track ~= "" then sync(snapshot(), false) end
    end
  end

  local function run()
    if not pcall(tick) then disconnect("sync_failed", true) end
  end

  local function stats()
    if not enabled() then return nil end
    return {
      state = session.state,
      applied = session.applied,
      skipped = session.skipped,
      metrics = {
        player = session.player,
        ios = session.ios,
        remote = session.remote,
        active = session.active,
        ack = session.ack,
        ack_ms = session.ack_ms,
        last = session.op,
        frames = session.frames,
        updates = session.updates,
        loads = session.loads,
        phone_size = session.phone_queue and #session.phone_queue or 0,
      },
    }
  end

  local function label()
    local status = ({
      connected = "Подключено",
      redirect = "Подключение",
      register = "Регистрация",
      signed_out = "Войдите в Яндекс",
      unsupported = "Нужно ядро с jarvis.ws",
      disabled = "Выключено",
      idle = "Ожидание",
    })[session.state] or ("Повтор подключения (" .. session.state .. ")")
    return status .. " · " .. title()
  end
  local timer

  local function configure()
    if not enabled() or not jarvis.ws then
      if timer then
        jarvis.timers.cancel(timer)
        timer = nil
      end
      disconnect(enabled() and "unsupported" or "disabled", false)
      session.phone_queue, session.expand = nil, false
      return
    end
    if not timer then timer = jarvis.timers.every(650, run) end
    if session.socket and (session.title ~= title() or session.token ~= account()) then
      disconnect("changed", false)
    end
  end
  return { configure = configure, stats = stats, label = label }
end)()
