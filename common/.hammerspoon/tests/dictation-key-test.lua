-- Compiles the real dictation-key.fnl and runs it against a fake hs; never
-- touches real input.
-- Usage: lua tests/dictation-key-test.lua   (from any directory)
local root = (arg[0]:match('^(.*)/[^/]*$') or '.')..'/..'
local function quote(s) return "'"..(s:gsub("'", "'\\''")).."'" end
-- Compile in a subprocess like run-dark-mode-tests.py does: require'ing
-- fennel.lua runs its command line, which starts a REPL with no arguments.
local pipe = assert(io.popen(('%s %s --compile %s'):format(
  quote(arg[-1] or 'lua'), quote(root..'/fennel.lua'), quote(root..'/dictation-key.fnl'))))
local compiled = pipe:read('a')
assert(pipe:close() and #compiled > 0, 'Fennel compilation of dictation-key.fnl failed')

local passed, failed = 0, 0
local function check(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print('PASS '..name)
  else failed = failed + 1; print('FAIL '..name..': '..tostring(err)) end
end

local BUNDLE = 'com.goodsnooze.MacWhisper'
local RCMD, LCMD = 54, 55
local types = {leftMouseDown=1, rightMouseDown=3, keyDown=10, keyUp=11, flagsChanged=12, otherMouseDown=25}
local masks = {command=0x100000, deviceLeftCommand=0x8, deviceRightCommand=0x10, nonCoalesced=0x100}
local props = {eventSourceUserData=42}
local watcherEvents = {launched=1, terminated=2, activated=5, deactivated=6}

local function contains(list, value)
  for _, v in ipairs(list) do if v == value then return true end end
  return false
end

local function create(o)
  o = o or {}
  local s = {clock=0, posted={}, timers={}, taps={}, watchers={}, tasks={}, logs={},
    running=(o.running ~= false), micInUse=(o.micInUse ~= false),
    -- MacWhisper stores these JSON-encoded, so `defaults read` prints them
    -- with the quotes, e.g. "pushToTalk" (seen with MacWhisper 16.3).
    prefs=o.prefs or {dictationActivationMode='"toggle"', dictationKeyboardButton='"rightCmd"'}}
  local function event(t, keycode, flags, userdata)
    local e = {t=t, keycode=keycode, flags=flags or 0, userdata=userdata or 0}
    function e:getType() return self.t end
    function e:getKeyCode() return self.keycode end
    function e:rawFlags(f) if f == nil then return self.flags end; self.flags = f; return self end
    function e:getProperty(p) assert(p == props.eventSourceUserData, 'unexpected property'); return self.userdata end
    function e:setProperty(p, v) assert(p == props.eventSourceUserData, 'unexpected property'); self.userdata = v; return self end
    function e:post() s.posted[#s.posted+1] = self; return self end
    return e
  end
  s.event = event
  local function timer(delay, fn, every)
    local t = {at=s.clock + delay*1e9, fn=fn, every=every, alive=true}
    function t:stop() self.alive = false; return self end
    function t:running() return self.alive end
    s.timers[#s.timers+1] = t; return t
  end
  local logger = {}
  for _, level in ipairs{'v', 'd', 'i', 'w', 'e', 'f'} do
    logger[level] = function(...)
      local parts = {level}
      for i = 1, select('#', ...) do parts[#parts+1] = tostring(select(i, ...)) end
      s.logs[#s.logs+1] = table.concat(parts, ' ')
    end
  end
  local app = {bundleID=function() return BUNDLE end}
  s.app = app
  local hs = {
    keycodes={map={rightcmd=RCMD, cmd=LCMD}},
    eventtap={
      new=function(ts, fn)
        local tap = {types=ts, fn=fn, enabled=false}
        function tap:start() self.enabled = true; return self end
        function tap:stop() self.enabled = false; return self end
        function tap:isEnabled() return self.enabled end
        s.taps[#s.taps+1] = tap; return tap
      end,
      event={types=types, rawFlagMasks=masks, properties=props,
        newKeyEvent=function(key, down, extra)
          assert(key == RCMD and type(down) == 'boolean' and extra == nil, 'unexpected newKeyEvent call')
          local e = event(types.flagsChanged, key, 0, 0); e.down = down; return e
        end}},
    timer={absoluteTime=function() return s.clock end,
      doAfter=function(delay, fn) return timer(delay, fn) end,
      doEvery=function(interval, fn) return timer(interval, fn, interval) end},
    application={
      get=function(hint) assert(hint == BUNDLE, 'looked up the wrong app'); return s.running and app or nil end,
      watcher={launched=watcherEvents.launched, terminated=watcherEvents.terminated,
        activated=watcherEvents.activated, deactivated=watcherEvents.deactivated,
        new=function(fn)
          local w = {fn=fn, alive=false}
          function w:start() self.alive = true; return self end
          function w:stop() self.alive = false; return self end
          s.watchers[#s.watchers+1] = w; return w
        end}},
    task={new=function(path, callback, args)
      assert(path == '/usr/bin/defaults', 'unexpected task '..tostring(path))
      assert(args[1] == 'read' and args[2] == BUNDLE, 'unexpected defaults arguments')
      local t = {callback=callback, args=args}
      function t:start() s.tasks[#s.tasks+1] = self; return self end
      return t
    end},
    audiodevice={allInputDevices=function() return {{inUse=function() return s.micInUse end}} end},
    logger={new=function() return logger end},
  }
  return s, hs
end

-- Finish every pending `defaults read`, answering from s.prefs.
local function finishTasks(s)
  local pending = s.tasks; s.tasks = {}
  for _, t in ipairs(pending) do
    local value = s.prefs[t.args[3]]
    if value then t.callback(0, value..'\n', '') else t.callback(1, '', 'does not exist') end
  end
end

local function advance(s, seconds)
  s.clock = s.clock + seconds*1e9
  for _, t in ipairs(s.timers) do
    if t.alive and not t.every and t.at <= s.clock then t.alive = false; t.fn() end
  end
end

-- Deliver an event to every enabled tap that listens for its type.
local function deliver(s, e)
  local deleted = false
  for _, tap in ipairs(s.taps) do
    if tap.enabled and contains(tap.types, e:getType()) and tap.fn(e) then deleted = true end
  end
  return deleted
end

local function rcmd(s, down)
  local flags = down and (masks.command | masks.deviceRightCommand | masks.nonCoalesced) or masks.nonCoalesced
  return deliver(s, s.event(types.flagsChanged, RCMD, flags))
end
local function tap(s) rcmd(s, true); advance(s, 0.1); rcmd(s, false) end
-- Second press comes 0.1 s after the first release.
local function doubleTap(s) tap(s); advance(s, 0.1); tap(s) end
local function keystroke(s) return deliver(s, s.event(types.keyDown, 0, masks.command)) end

-- Number of synthetic right-command taps sent, after letting key-ups fire.
local function toggles(s)
  advance(s, 0.1)
  local downs, ups = 0, 0
  for _, e in ipairs(s.posted) do
    if e.down then downs = downs + 1 else ups = ups + 1 end
  end
  assert(downs == ups, ('unbalanced synthetic keys: %d down, %d up'):format(downs, ups))
  return downs
end

local function boot(o)
  local s, hs = create(o)
  local env = setmetatable({hs=hs}, {__index=_G})
  local m = assert(load(compiled, '=dictation-key', 't', env))()
  m.start()
  finishTasks(s)
  return s, m
end

local function state(m) return m.status().state end

check('a single quick tap starts at once, then stops after the double-tap window', function()
  local s, m = boot()
  assert(rcmd(s, true) == true, 'physical press was not swallowed')
  advance(s, 0.1)
  assert(rcmd(s, false) == true, 'physical release was not swallowed')
  assert(#s.posted == 2 and s.posted[1].down, 'expected one start tap so far')
  assert(state(m) == 'pending', 'expected to wait for a second tap, got '..tostring(state(m)))
  advance(s, 0.5)
  assert(toggles(s) == 2, 'expected the stray tap to be stopped')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
  local down, up = s.posted[1], s.posted[2]
  assert(down.flags & masks.deviceRightCommand ~= 0 and down.flags & masks.command ~= 0, 'key-down lacks right-command flags')
  assert(up.flags & masks.deviceRightCommand == 0 and up.flags & masks.command == 0, 'key-up still has command flags')
  assert(down.userdata ~= 0 and down.userdata == up.userdata, 'synthetic events are not marked')
end)

check('double tap starts hands-free dictation with one synthetic tap', function()
  local s, m = boot()
  tap(s); advance(s, 0.1)
  assert(rcmd(s, true) == true, 'second press was not swallowed')
  advance(s, 0.1)
  assert(rcmd(s, false) == true, 'second release was not swallowed')
  advance(s, 2)
  assert(toggles(s) == 1, 'expected exactly one toggle')
  assert(state(m) == 'latched', 'expected hands-free, got '..tostring(state(m)))
end)

check('a second tap after the window is just another single tap', function()
  local s, m = boot()
  tap(s); advance(s, 0.5); tap(s); advance(s, 0.5)
  assert(toggles(s) == 4, 'expected two start-stop pairs')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('tap then hold is push-to-talk without restarting', function()
  local s, m = boot()
  tap(s); advance(s, 0.1)
  local before = #s.posted
  rcmd(s, true)
  assert(#s.posted == before, 'second press sent a toggle')
  advance(s, 0.6); rcmd(s, false)
  assert(toggles(s) == 2, 'expected one start and one stop')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('a right-command shortcut as the second press counts as a hold', function()
  local s, m = boot()
  tap(s); advance(s, 0.1)
  rcmd(s, true)
  assert(keystroke(s) == false, 'shortcut key was swallowed')
  advance(s, 0.1); rcmd(s, false)
  assert(toggles(s) == 2, 'chord left dictation running')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('stopping during the double-tap window stops the recording', function()
  local s, m = boot()
  tap(s)
  m.stop()
  assert(toggles(s) == 2, 'reload left a single tap recording')
  for _, t in ipairs(s.timers) do assert(not t.alive, 'timer still running') end
end)

check('holding is push-to-talk', function()
  local s, m = boot()
  rcmd(s, true); advance(s, 0.6); rcmd(s, false)
  assert(toggles(s) == 2, 'expected start and stop toggles')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('recording starts on the press, not after the hold threshold', function()
  local s = boot()
  rcmd(s, true)
  assert(#s.posted == 1 and s.posted[1].down, 'start was not sent at key-down')
end)

check('tap while hands-free stops it', function()
  local s, m = boot()
  doubleTap(s); advance(s, 5); tap(s)
  assert(toggles(s) == 2, 'expected start and stop')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('long press while hands-free only stops', function()
  local s, m = boot()
  doubleTap(s); advance(s, 5)
  rcmd(s, true); advance(s, 1); rcmd(s, false)
  assert(toggles(s) == 2, 'long press restarted dictation')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('a quick right-command shortcut counts as a hold', function()
  local s, m = boot()
  rcmd(s, true)
  assert(keystroke(s) == false, 'shortcut key was swallowed')
  advance(s, 0.1); rcmd(s, false)
  assert(toggles(s) == 2, 'chord left dictation running')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('only listens to other keys while right command is held', function()
  local s = boot()
  local function chordTapEnabled()
    for _, t in ipairs(s.taps) do
      if contains(t.types, types.keyDown) and t.enabled then return true end
    end
    return false
  end
  assert(not chordTapEnabled(), 'key tap enabled while idle')
  rcmd(s, true); assert(chordTapEnabled(), 'key tap not enabled while held')
  advance(s, 0.1); rcmd(s, false); assert(not chordTapEnabled(), 'key tap still enabled while hands-free')
  assert(keystroke(s) == false, 'typing while hands-free was swallowed')
end)

check('own synthetic events pass through untouched', function()
  local s = boot()
  rcmd(s, true)
  local before = #s.posted
  assert(deliver(s, s.posted[1]) == false, 'synthetic event was swallowed')
  assert(#s.posted == before, 'synthetic event caused another post')
end)

check('other modifier keys pass through', function()
  local s = boot()
  local leftDown = s.event(types.flagsChanged, LCMD, masks.command | masks.deviceLeftCommand | masks.nonCoalesced)
  assert(deliver(s, leftDown) == false, 'left command was swallowed')
  assert(#s.posted == 0, 'left command sent a toggle')
end)

check('right command is left alone when MacWhisper is not running', function()
  local s = boot{running=false}
  assert(rcmd(s, true) == false and rcmd(s, false) == false, 'key swallowed with MacWhisper closed')
  assert(#s.posted == 0, 'sent a toggle with MacWhisper closed')
end)

check('right command is left alone in push-to-talk mode', function()
  local s = boot{prefs={dictationActivationMode='"pushToTalk"', dictationKeyboardButton='"rightCmd"'}}
  assert(rcmd(s, true) == false and rcmd(s, false) == false, 'key swallowed in push-to-talk mode')
  assert(#s.posted == 0, 'sent a toggle in push-to-talk mode')
end)

check('right command is left alone when MacWhisper uses another key', function()
  local s = boot{prefs={dictationActivationMode='"toggle"', dictationKeyboardButton='"rightOpt"'}}
  assert(rcmd(s, true) == false, 'key swallowed when MacWhisper uses right option')
  assert(#s.posted == 0, 'sent a toggle when MacWhisper uses right option')
end)

check('reads MacWhisper\'s quoted settings as plain values', function()
  local _, m = boot()
  local st = m.status()
  assert(st.mode == 'toggle' and st.button == 'rightCmd',
    ('got mode=%s button=%s'):format(tostring(st.mode), tostring(st.button)))
end)

check('settings are re-read when MacWhisper loses focus', function()
  local s = boot{prefs={dictationActivationMode='"pushToTalk"', dictationKeyboardButton='"rightCmd"'}}
  s.prefs.dictationActivationMode = '"toggle"'
  for _, w in ipairs(s.watchers) do
    if w.alive then w.fn('MacWhisper', watcherEvents.deactivated, s.app) end
  end
  finishTasks(s)
  assert(rcmd(s, true) == true, 'still inactive after switching MacWhisper to toggle')
end)

check('trusts its own state while the microphone is in use', function()
  local s, m = boot{micInUse=true}
  doubleTap(s); advance(s, 5); rcmd(s, true)
  assert(state(m) == 'stopping', 'expected a stop, got '..tostring(state(m)))
end)

check('resyncs when the microphone shows MacWhisper already stopped', function()
  local s, m = boot()
  doubleTap(s); advance(s, 5)
  s.micInUse = false            -- e.g. dictation was cancelled in MacWhisper
  doubleTap(s)
  assert(toggles(s) == 2, 'expected the press to start a new dictation')
  assert(state(m) == 'latched', 'expected hands-free again, got '..tostring(state(m)))
end)

check('does not resync right after starting, before the microphone opens', function()
  local s, m = boot()
  doubleTap(s)
  s.micInUse = false
  advance(s, 0.3); rcmd(s, true)
  assert(state(m) == 'stopping', 'quick stop was treated as a start')
end)

check('a missed release does not wedge the state', function()
  local s, m = boot()
  rcmd(s, true); advance(s, 0.6)
  rcmd(s, true)                 -- release never arrived; this press must stop
  advance(s, 0.1); rcmd(s, false)
  assert(toggles(s) == 2, 'expected start and stop')
  assert(state(m) == 'idle', 'expected idle, got '..tostring(state(m)))
end)

check('stop disables taps, watchers and timers', function()
  local s, m = boot()
  m.stop()
  for _, t in ipairs(s.taps) do assert(not t.enabled, 'tap still enabled') end
  for _, w in ipairs(s.watchers) do assert(not w.alive, 'watcher still running') end
  for _, t in ipairs(s.timers) do assert(not t.alive, 'timer still running') end
end)

print(('Dictation key: %d passed, %d failed, %d checks'):format(passed, failed, passed + failed))
os.exit(failed == 0 and 0 or 1)
