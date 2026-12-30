-- Lua 5.4. Проверяем собранный плагин без сети, реального аккаунта и аудиоустройств.
-- Если окружение не предоставляет JSON, имитируем транспорт через локальные ссылки.
local function memory_codec()
  local data = {}
  local function encode(t)
    if type(t) == "table" and not next(t) then return "[]" end
    data[#data + 1] = t
    return "{" .. #data .. "}"
  end
  local function decode(s)
    if s == "[]" then return {} end
    return assert(data[tonumber(s:match("^{(%d+)}$"))])
  end
  return { encode = encode, decode = decode }
end
local json = json or memory_codec()

local function track(id) return { id = id, title = "T", durationMs = 210000, albums = { { id = "66" } } } end
local function fetch(url)
  local function ok(v) return { ok = true, status = 200, body = json.encode(v) } end
  if url:match("/download%-info") then
    return ok({ result = { { codec = "mp3", downloadInfoUrl = "https://audio.example.org/info" } } })
  elseif url:match("^https://audio%.example%.org/info") then
    return ok({ host = "audio.example.org", path = "/file", ts = "42", s = "sample" })
  elseif url:match("/users/44/playlists/42") then
    return ok({ result = { tracks = { track("10"), track("11"), track("12"), track("13"), track("14") } } })
  end
  local id = url:match("/tracks/(%d+)$")
  if id and id ~= "999" then return ok({ result = { track(id) } }) end
  return { ok = false, status = 404 }
end
local now, serial, gen, pos = 1700000000000, 0, 0, 0
local calls, closed, out, store, timers = {}, {}, {}, { access_token = "test-only" }, {}
jarvis = {
  json = json,
  fetch = fetch,
  md5 = function() return "dummy" end,
  now = function() return now end,
  random = math.random,
  normalize = function(s) return s end,
  norm = function(s) return s end,
  settings = {},
  urlencode = function(s) return s end,
  log = print,
  status = function() end,
  audio = {
    state = function() return { generation = gen, pos = pos, playing = true } end,
    play = function(url, opt)
      gen = gen + 1
      pos = opt.start_sec
      return { ok = true, generation = gen }
    end,
    stop = function() end,
  },
  timers = {
    every = function(t, f)
      timers[t] = f
      return t
    end,
    after = function() end,
    cancel = function(t) timers[t] = nil end,
  },
  store = { get = function(k) return store[k] end, set = function(k, v) store[k] = v end },
  ws = {
    open = function(url, h, cb)
      serial = serial + 1
      calls[serial] = { url = url, h = h.headers, cb = cb }
      return serial
    end,
    send = function(id, s, k)
      assert(id == serial and not closed[id])
      if k ~= "ping" then out[#out + 1] = json.decode(s) end
      return true
    end,
    close = function(id) closed[id] = true end,
  },
}

store.accounts_json = json.encode({
  { uid = "101", token = "test-only", label = "Первый" },
  { uid = "102", token = "test-second", label = "Второй" },
})
local plugin = dofile("main.lua")
plugin.init()
assert(not timers[650] and serial == 0)
local ws = jarvis.ws
jarvis.settings.ynison_enabled = true
jarvis.ws = nil
plugin.configure()
assert(not timers[650] and plugin.music({ op = "state" }).state.ynison.state == "unsupported")
assert(not plugin.music({ op = "play_id", args = { id = "40" } }).error)
assert(plugin.music({ op = "state" }).state.track.ID == "40")
assert(not plugin.music({ op = "stop" }).error)
gen = 0
jarvis.ws = ws
plugin.configure()
plugin.configure()
assert(plugin.page_render().fields.ynison_status.value:find("YaJarvis", 1, true))
local function tick()
  now = now + 650
  timers[650]()
end
local function evt(kind, m, sid)
  sid = sid or serial
  calls[sid].cb({ type = kind, id = sid, data = m and json.encode(m) })
end
local function get() return plugin.music({ op = "state" }).state end
tick()
assert(serial == 1 and calls[1].h.Authorization == "OAuth test-only")
evt("text", { host = "music.yandex.ru.unauthorized.example.org", redirectTicket = "test" })
assert(serial == 1 and closed[1] and get().ynison.state == "host")
now = now + 10000
tick()
evt("text", { host = "server.music.yandex.net:443", redirect_ticket = "test", session_id = "42" })
assert(closed[2] and serial == 3)
evt("open")
local hello = out[#out].updateFullState
assert(hello.isCurrentlyActive == false and json.encode(hello.playerState.playerQueue.playableList) == "[]")
local id = hello.device.info.deviceId
local n = 0
local function frame(ids, idx, paused, position)
  n = n + 1
  local q = {
    entityType = "PLAYLIST",
    entityId = "44:42",
    playableList = {},
    currentPlayableIndex = idx - 1,
    version = { deviceId = "iphone", version = tostring(n), timestampMs = now },
  }
  for _, v in ipairs(ids) do
    q.playableList[#q.playableList + 1] = { playableId = v, playableType = "TRACK" }
  end
  return {
    devices = {
      { info = { deviceId = id } },
      { info = { deviceId = "i", type = "IOS" }, capabilities = { canBeRemoteController = true } },
    },
    activeDeviceIdOptional = id,
    timestampMs = now,
    playerState = {
      playerQueue = q,
      status = { version = q.version, paused = paused, progressMs = position or 0 },
    },
  }
end
local m = frame({ "11", "12", "13" }, 2, false)
evt("text", m)
evt("text", m)
assert(gen == 0 and get().ynison.state == "connected", "must not play at registration")
m = frame({ "11", "12", "13" }, 2, false, 4000)
evt("text", m)
assert(gen == 1 and get().track.ID == "12" and pos == 4 and get().ynison.metrics.loads == 1)
evt("text", m)
assert(gen == 1)
tick()
assert(get().ynison.metrics.phone_size == 5)
evt("text", frame({ "11", "12", "13" }, 2, true))
assert(get().paused)
evt("text", frame({ "11", "12", "13" }, 2, false))
assert(not get().paused)
evt("text", frame({ "11", "12", "13" }, 2, false, 30000))
assert(pos == 30)
evt("text", frame({ "11", "12", "13" }, 3, false))
assert(get().track.ID == "13")
evt("text", frame({ "11", "12", "13" }, 2, false))
assert(get().track.ID == "12")
evt("text", frame({ "11", "12", "13" }, 3, false))
assert(get().track.ID == "13")
assert(not plugin.music({ op = "next" }).error)
tick()
local published = out[#out].updatePlayerState.playerState
local q = published.playerQueue
assert(q.playableList[q.currentPlayableIndex + 1].playableId == "14")
evt("text", { activeDeviceIdOptional = id, playerState = published })
assert(get().ynison.metrics.ack)
local stale = frame({ "15" }, 1, false)
stale.timestampMs = now + 25000
evt("text", stale)
assert(get().track.ID == "14")
local bad = frame({ "11", "17" }, 2, false)
bad.playerState.playerQueue.shuffleOptional = { playableIndices = { 1, 1 } }
evt("text", bad)
assert(get().track.ID == "14")
evt("text", frame({ "999" }, 1, false))
assert(get().track.ID == "14")
evt("text", frame({ "18" }, 1, false))
assert(get().track.ID == "18")

-- При отключении даже запоздавшие события старого сокета не должны менять трек.
jarvis.settings.ynison_enabled = false
plugin.configure()
assert(closed[3] and not timers[650] and get().ynison == nil)
evt("text", frame({ "11" }, 1, false), 3)
assert(get().track.ID == "18")
jarvis.settings.ynison_enabled = true
jarvis.settings.ynison_name = "Гостиная"
plugin.configure()
tick()
evt("text", { host = "test.music.yandex.ru", redirectTicket = "ok" })
evt("open")
local info = out[#out].updateFullState.device.info
assert(info.deviceId == id and info.title == "Гостиная")
evt("error")
local attempts = serial
tick()
assert(serial == attempts)
now = now + 60000
tick()
assert(serial == attempts + 1)
-- Смена аккаунта завершает старое соединение. Поздний ответ с прежнего сокета игнорируется.
local previous = serial
plugin.panel_action({ action = "disconnect", step = "disconnect-account", value = "101" })
tick()
assert(closed[previous] and serial == previous + 1)
assert(calls[serial].h.Authorization == "OAuth test-second")
evt("text", { host = "test.music.yandex.ru", redirectTicket = "old" }, previous)
assert(serial == previous + 1)
evt("text", { host = "test.music.yandex.ru", redirectTicket = "new" })
evt("open")
evt("text", frame({ "15" }, 1, false))
assert(not get().active)
local ids = {}
for i = 1, 640 do
  ids[i] = tostring(i + 1000)
end
evt("text", frame(ids, 602, false))
assert(get().track.ID == "1602" and get().ynison.metrics.phone_size == 512)
local shuffled = frame({ "22", "23", "24" }, 3, false)
shuffled.playerState.playerQueue.shuffleOptional = { playableIndices = { 1, 2, 0 } }
evt("text", shuffled)
assert(get().track.ID == "24")
assert(not plugin.music({ op = "next" }).error and get().track.ID == "22")
print("Ynison OK")
