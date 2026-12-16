;;; Right ⌘ for MacWhisper dictation: hold to talk, double-tap for hands-free.
;;
;; MacWhisper (16.3) has one dictation key and one mode, either push-to-talk
;; or toggle.  Set MacWhisper to toggle mode on right ⌘.  This module then
;; swallows the physical right ⌘ and sends MacWhisper synthetic taps:
;;
;;   press while idle         tap: recording starts at once
;;   release after a hold     tap: recording stops (push-to-talk)
;;   release after a tap      nothing yet: wait double-tap-seconds for a
;;                            second press; if none comes, tap: recording
;;                            stops (a stray tap opens the mic only briefly)
;;   second press in time     nothing: the first recording keeps going;
;;                            released quickly it stays on (hands-free),
;;                            after a hold it stops (push-to-talk)
;;   press while hands-free   tap: recording stops; its release does nothing
;;
;; Nothing is held down while hands-free, so typing and clicking work
;; normally.  A press used in a shortcut (another key or a click while right ⌘
;; is down) counts as a hold, so quick right-⌘ shortcuts don't leave
;; dictation running.
;;
;; It only steps in while MacWhisper is running with dictationActivationMode
;; "toggle" and dictationKeyboardButton "rightCmd", read from its defaults at
;; start, when MacWhisper launches, and whenever MacWhisper loses focus (that
;; is, after you leave its settings).  Otherwise right ⌘ is left alone.
;;
;; Tests: lua tests/dictation-key-test.lua

(local bundle-id "com.goodsnooze.MacWhisper")
(local log (hs.logger.new "dictation-key" "info"))

;; Tweak from the Lua console, e.g.
;;   init_fennel.dictation.config["hold-seconds"] = 0.4
(local config {;; Shorter presses are taps; longer are holds.
               :hold-seconds 0.3
               ;; After a tap, how long a second press has to start to make
               ;; it a double tap.  This is also how long a stray tap keeps
               ;; the microphone open.
               :double-tap-seconds 0.35
               ;; Delay between each synthetic key-down and its key-up.
               :tap-gap-seconds 0.02
               ;; A press this long after going hands-free first checks the
               ;; microphone.  If no input device is in use, MacWhisper
               ;; stopped on its own (e.g. you cancelled it), so the press
               ;; starts a new dictation instead of "stopping" a dead one.
               :resync-after-seconds 1.5})

(local event hs.eventtap.event)
(local types event.types)
(local masks event.rawFlagMasks)
(local source-data event.properties.eventSourceUserData)
(local right-cmd hs.keycodes.map.rightcmd)
;; Stamped on our own events so our tap lets them through ("MWDK").
(local marker 0x4D57444B)

;; :idle      no dictation running
;; :holding   recording during this press; its release decides tap or hold
;; :pending   recording after one tap; waiting for a second press
;; :latched   hands-free dictation running
;; :stopping  stopped on this press; its release does nothing
(var state :idle)
(var pressed-at 0)
(var latched-at 0)
(var chorded false)
(var second-press false)
(var pending-stop nil)
(local prefs {})
(var reported nil)
(var outstanding 0)
(local running-tasks {})
(var pending-up nil)
(var modifier-tap nil)
(var chord-tap nil)
(var app-watcher nil)
(var watchdog nil)

(fn now [] (/ (hs.timer.absoluteTime) 1e9))

;;; Talking to MacWhisper

(fn post-key [down?]
  (doto (event.newKeyEvent right-cmd down?)
    (: :rawFlags (if down?
                     (bor masks.command masks.deviceRightCommand
                          masks.nonCoalesced)
                     masks.nonCoalesced))
    (: :setProperty source-data marker)
    (: :post)))

(fn flush-key-up []
  "Send the key-up for the last synthetic tap now, if it is still pending."
  (when pending-up
    (pending-up:stop)
    (set pending-up nil)
    (post-key false)))

(fn send-toggle []
  (log.d "toggle" state)
  (flush-key-up)
  (post-key true)
  (set pending-up (hs.timer.doAfter config.tap-gap-seconds flush-key-up)))

(fn mic-idle? []
  "True only if every input device says it is not in use."
  (accumulate [idle true _ device (ipairs (hs.audiodevice.allInputDevices))]
    (and idle (= false (device:inUse)))))

;;; MacWhisper's settings

(fn configured? []
  (and (= prefs.mode "toggle") (= prefs.button "rightCmd")))

(fn active? []
  (and (configured?) (not= nil (hs.application.get bundle-id))))

(fn report []
  (let [msg (if (configured?)
                "active: MacWhisper is in toggle mode on right ⌘"
                (.. "inactive: MacWhisper dictationActivationMode="
                    (tostring prefs.mode) ", dictationKeyboardButton="
                    (tostring prefs.button) " (needs toggle and rightCmd)"))]
    (when (not= msg reported)
      (set reported msg)
      (log.i msg))))

(fn read-pref [key field]
  (var task nil)
  (set task
       (hs.task.new "/usr/bin/defaults"
                    (fn [rc out _err]
                      (tset running-tasks task nil)
                      ;; MacWhisper stores these JSON-encoded, so the value
                      ;; read back is "\"toggle\"": drop the quotes.
                      (tset prefs field (when (= rc 0)
                                          (out:match "^%s*\"?(.-)\"?%s*$")))
                      (set outstanding (- outstanding 1))
                      (when (<= outstanding 0) (report)))
                    ["read" bundle-id key]))
  (tset running-tasks task true)
  (task:start))

(fn refresh-prefs []
  (set outstanding (+ outstanding 2))
  (read-pref "dictationActivationMode" :mode)
  (read-pref "dictationKeyboardButton" :button))

(fn on-app-event [_name kind app]
  (when (and app
             (or (= kind hs.application.watcher.launched)
                 (= kind hs.application.watcher.deactivated))
             (= (app:bundleID) bundle-id))
    (refresh-prefs)))

;;; The key itself

(fn listen-for-chords [on?]
  (when chord-tap
    (if on? (chord-tap:start) (chord-tap:stop))))

(fn cancel-pending-stop []
  (when pending-stop
    (pending-stop:stop)
    (set pending-stop nil)))

(fn stop-single-tap []
  "No second press came in time: stop what the single tap started."
  (set pending-stop nil)
  (when (= state :pending)
    (send-toggle)
    (set state :idle)))

(fn press []
  ;; Another press before the last release means that release went missing
  ;; (e.g. the tap was briefly disabled); work out where that left us.
  (case state
    :holding (do (set state :latched) (set latched-at pressed-at))
    :stopping (set state :idle))
  (if (not (active?))
      (do (cancel-pending-stop) (set state :idle) false)
      (let [t (now)
            stop? (and (= state :latched)
                       (or (< (- t latched-at) config.resync-after-seconds)
                           (not (mic-idle?))))]
        (when (and (= state :latched) (not stop?))
          (log.i "no microphone in use, so MacWhisper already stopped; starting again"))
        (set pressed-at t)
        (set chorded false)
        (set second-press (= state :pending))
        ;; A second press in time leaves the first tap's recording running.
        (if second-press (cancel-pending-stop) (send-toggle))
        (set state (if stop? :stopping :holding))
        (listen-for-chords (= state :holding))
        true)))

(fn release []
  (listen-for-chords false)
  (case state
    :holding (if (or chorded (>= (- (now) pressed-at) config.hold-seconds))
                 (do (send-toggle) (set state :idle))
                 second-press
                 (do (set state :latched) (set latched-at (now)))
                 (do (set state :pending)
                     (set pending-stop (hs.timer.doAfter config.double-tap-seconds
                                                         stop-single-tap))))
    :stopping (set state :idle))
  true)

(fn on-modifier [e]
  (if (or (= (e:getProperty source-data) marker)
          (not= (e:getKeyCode) right-cmd))
      false
      (not= 0 (band (e:rawFlags) masks.deviceRightCommand))
      (press)
      (or (= state :holding) (= state :stopping))
      (release)
      false))

(fn on-chord [e]
  (when (and (= state :holding) (not= (e:getProperty source-data) marker))
    (set chorded true))
  false)

;;; Lifecycle

(fn stop []
  ;; Don't leave a single tap's recording running across a reload.
  (cancel-pending-stop)
  (stop-single-tap)
  (flush-key-up)
  (when modifier-tap (modifier-tap:stop))
  (when chord-tap (chord-tap:stop))
  (when app-watcher (app-watcher:stop))
  (when watchdog (watchdog:stop))
  (set state :idle))

(fn start []
  (stop)
  (set modifier-tap (hs.eventtap.new [types.flagsChanged] on-modifier))
  (set chord-tap (hs.eventtap.new [types.keyDown types.leftMouseDown
                                   types.rightMouseDown types.otherMouseDown]
                                  on-chord))
  (set app-watcher (hs.application.watcher.new on-app-event))
  ;; If macOS ever disables the tap, right ⌘ reaches MacWhisper directly and
  ;; works as a plain toggle until this turns it back on.
  (set watchdog (hs.timer.doEvery 60
                                  (fn []
                                    (when (and modifier-tap
                                               (not (modifier-tap:isEnabled)))
                                      (log.w "event tap was disabled; re-enabling")
                                      (modifier-tap:start)))))
  (modifier-tap:start)
  (app-watcher:start)
  (refresh-prefs))

(fn status []
  {: state
   :mode prefs.mode
   :button prefs.button
   :running (not= nil (hs.application.get bundle-id))
   :tap-enabled (if modifier-tap (modifier-tap:isEnabled) false)})

{: start : stop : status : config : log}
