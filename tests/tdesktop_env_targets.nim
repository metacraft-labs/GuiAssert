## The desktop-environment targets, each against its REAL compositor.
##
## Build & run (inside `nix develop`, Linux only):
##   nim c -r tests/tdesktop_env_targets.nim
##   GUIENV_TARGETS=gnome nim c -r tests/tdesktop_env_targets.nim
##
## ONE suite, run unchanged on every target (default: sway, then GNOME). Each
## case starts a private session — compositor, session bus, settings portal —
## drives it through the target interface, and checks the result against
## the COMPOSITOR's own report, never against the driver's intent. The
## windows are real Wayland clients: `wm_probe map hold=MS` maps a 320x200
## grey window and keeps it open.
##
## The one per-target table is `measured`: the values each target's facts
## are expected to measure, which is a test OF the target's measurement —
## not a scenario branching on a desktop's name.
##
## MOCKS: none. Real compositors (sway; GNOME Shell with Mutter), a real
## dbus-daemon and a real xdg-desktop-portal. The failed-start cases name
## `false` as the shell, or a portal frontend that does not exist: a fault
## injected through the variable the target reads, so the real start path
## runs up to that point.
##
## The headless sway target is also checked to run its compositor on its own
## session bus, started directly rather than through a bus launcher. Beyond
## the shared suite: a start that fails leaves no process and no runtime
## directory behind; GNOME Shell's GL drivers come from the pinned mesa,
## never from the host's /run/opengl-driver; and the private session bus
## activates the pinned AT-SPI bus launcher for a client that asks for it,
## and no service from a data directory of the environment it starts in
## (the host's /usr/share, the user's ~/.local/share).
##
## NEGATIVE CONTROLS: a stopped target makes `windows` and pointer operations
## fail BY NAME (`EnvError` naming the target and operation); an unknown
## fact, setting or key is refused rather than answered.

import std/[os, osproc, strtabs, strutils, tables, tempfiles, unittest]
import gui_assert/desktop_env
import gui_assert/desktop_env/[gnome, helpers, runtime_dir, session_bus, sway]

const probeApp = "gui-assert-wm-probe"

let measured = {
  "sway": {"decorations.default": "server", "decorations.serverAvailable": "true",
           "decorations.honoursClientRequest": "floating-only",
           "window.canMinimize": "false", "window.canMaximize": "false",
           "window.canFullscreen": "true", "window.hasWindowMenu": "true"}.toTable,
  "gnome": {"decorations.default": "client", "decorations.serverAvailable": "false",
            "decorations.honoursClientRequest": "always",
            "window.canMinimize": "true", "window.canMaximize": "true",
            "window.canFullscreen": "true", "window.hasWindowMenu": "true"}.toTable,
}.toTable

proc newTarget(name: string): TargetEnvironment =
  case name
  of "sway": newSwayTarget(1280, 800)
  of "gnome": newGnomeTarget(1280, 800)
  else: raise newException(ValueError, "unknown target " & name)

proc holdWindow(t: TargetEnvironment; ms = 30000): Process =
  t.spawn(@[helper("wm_probe"), "map", "hold=" & $ms])

proc byPid(t: TargetEnvironment; pid: int): EnvWindow =
  t.waitUntil("window of pid " & $pid, proc(): bool =
    for w in t.windows():
      if w.pid == pid: return true
    false)
  for w in t.windows():
    if w.pid == pid: return w

for name in getEnv("GUIENV_TARGETS", "sway,gnome").split(','):
  suite "desktop targets — " & name:

    var t: TargetEnvironment

    setup:
      t = newTarget(name)
      t.start()

    teardown:
      t.stop()

    test "facts are measured from the compositor":
      for fact, value in measured[name]:
        checkpoint fact
        check t.fact(fact).value == value
        check t.fact(fact).provenance == fpMeasured

    test "an unknown fact is refused by name, never answered":
      expect EnvError:
        discard t.fact("window.canTeleport")

    test "a window is read back from the compositor":
      let p = t.holdWindow()
      let w = t.byPid(p.processID)
      check w.appId == probeApp
      check wsFloating in w.states
      check w.rect.w == 320 and w.rect.h == 200

    test "a click with the pointer device focuses the window under it":
      # Two windows apart; the desktop focuses the one clicked. Focus is read
      # back from the compositor, so this shows the pointer DEVICE reaches its
      # own input routing at the position the driver named.
      proc placed(pid, x, y: int): EnvWindow =
        t.placeWindow(t.byPid(pid), x, y)
        t.waitUntil("pid " & $pid & " at " & $x & "," & $y, proc(): bool =
          let w = t.byPid(pid)
          w.rect.x == x and w.rect.y == y)
        result = t.byPid(pid)
        discard t.captureSettled(result.rect)
      let first = t.holdWindow().processID
      discard placed(first, 40, 80)
      let second = t.holdWindow().processID
      discard placed(second, 700, 400)
      for target in [first, second, first]:
        t.click(t.byPid(target).rect.center)
        t.waitUntil("pid " & $target & " focused by a click", proc(): bool =
          t.byPid(target).focused)

    test "a capture returns the frame at the requested size":
      let p = t.holdWindow()
      let w = t.byPid(p.processID)
      let img = t.captureSettled(w.rect)
      check img.width == 320 and img.height == 200
      # The probe fills its buffer with 0x80 grey.
      check img.pixel(160, 100) == (0x80'u8, 0x80'u8, 0x80'u8)

    test "a region partly off the output is captured at the size asked, off-screen black":
      let p = t.holdWindow()
      let w = t.byPid(p.processID)
      t.placeWindow(w, 1280 - 100, 300)
      t.waitUntil("placed half off the output", proc(): bool =
        t.byPid(p.processID).rect.x == 1180)
      let r = t.byPid(p.processID).rect
      let img = t.captureSettled(r)
      check (img.width, img.height) == (r.w, r.h)
      check img.pixel(50, 100) == (0x80'u8, 0x80'u8, 0x80'u8)   # on screen
      check img.pixel(r.w - 10, 100) == (0'u8, 0'u8, 0'u8)      # past the edge

    test "fullscreen from the desktop's side":
      let p = t.holdWindow()
      let w = t.byPid(p.processID)
      t.setFullscreen(w, true)
      t.waitUntil("fullscreen", proc(): bool = wsFullscreen in t.byPid(p.processID).states)
      t.setFullscreen(t.byPid(p.processID), false)
      t.waitUntil("restored", proc(): bool = wsFullscreen notin t.byPid(p.processID).states)

    test "key chords and text are injected":
      t.keys("ctrl+shift+a")
      t.keys("Escape")
      t.typeText("hello")
      expect EnvError:
        t.keys("ctrl+NoSuchKeyName")

    test "a configured setting is served by the session's settings portal":
      t.configure("buttonLayout", "close,minimize:maximize")
      check t.fact("buttonLayout").value == "close,minimize:maximize"
      check t.fact("buttonLayout").provenance == fpConfigured
      t.configure("buttonLayout", ":close")
      check t.fact("buttonLayout").value == ":close"

    test "an unknown setting is refused":
      expect EnvError:
        t.configure("wallpaper", "none")

    test "operations on a stopped target fail by name":
      t.stop()
      try:
        discard t.windows()
        fail()
      except EnvError as e:
        check e.target == name
        check e.operation == "windows"
      expect EnvError:
        t.pointerMove(10, 10)

# ---------------------------------------------------------------------------
# The headless sway target's own session
# ---------------------------------------------------------------------------

proc statFields(pid: int): seq[string] =
  ## The fields of `/proc/<pid>/stat` after the command name (proc(5)):
  ## [0] is the state, [1] the parent pid. Empty when the process is gone.
  try:
    let stat = readFile("/proc/" & $pid & "/stat")
    stat[stat.rfind(')') + 1 .. ^1].splitWhitespace
  except IOError, OSError:
    @[]

proc environOf(pid: int): StringTableRef =
  ## The environment `pid` was started with (`/proc/<pid>/environ`).
  result = newStringTable(modeCaseSensitive)
  for entry in readFile("/proc/" & $pid & "/environ").split('\0'):
    let eq = entry.find('=')
    if eq > 0: result[entry[0 ..< eq]] = entry[eq + 1 .. ^1]

if "sway" in getEnv("GUIENV_TARGETS", "sway,gnome").split(','):
  suite "the headless sway target's session":

    test "the compositor runs on the target's own session bus, not a launcher's":
      # The compositor must not need a bus it did not get from the target:
      # nixpkgs' `sway` wrapper, given no DBUS_SESSION_BUS_ADDRESS, runs it
      # under `dbus-run-session`, whose daemon reads the host's
      # /etc/dbus-1/session.conf and fails where there is none. So the
      # compositor is the process the target started (its parent is this
      # process, with no launcher between), and its bus is the target's.
      let t = newSwayTarget(640, 480)
      t.start()
      let sock = t.sessionEnv["SWAYSOCK"].extractFilename   # sway-ipc.<uid>.<pid>.sock
      let pid = parseInt(sock.split('.')[2])
      check statFields(pid).len > 1
      check statFields(pid)[1] == $getCurrentProcessId()
      let env = environOf(pid)
      check env.getOrDefault("DBUS_SESSION_BUS_ADDRESS") ==
            t.sessionEnv["DBUS_SESSION_BUS_ADDRESS"]
      t.stop()
      # Stopped and reaped: no process of that pid is left running.
      let after = statFields(pid)
      check after.len == 0 or after[0] == "Z" or
            after[1] != $getCurrentProcessId()

# ---------------------------------------------------------------------------
# What a session leaves behind, and what it reads from the host
# ---------------------------------------------------------------------------

proc processesUsing(dir: string): seq[string] =
  ## This user's live processes (but this one) with an argument naming a
  ## path INSIDE `dir` (the session's bus socket, sway's config) or whose
  ## `XDG_RUNTIME_DIR` is `dir`, as "pid: command line". A path inside, not
  ## the directory itself: an unrelated process that merely lists /tmp
  ## (measured: another session's `du -sx /tmp/*`) names `dir` and is no
  ## leftover of the session.
  for kind, path in walkDir("/proc"):
    let name = path.extractFilename
    if name.len == 0 or not name.allCharsInSet(Digits): continue
    if parseInt(name) == getCurrentProcessId(): continue
    let fields = statFields(parseInt(name))
    if fields.len == 0 or fields[0] == "Z": continue
    let args = readProcFile(path / "cmdline").split('\0')
    var inside = false
    for a in args:
      if (dir & "/") in a: inside = true
    if inside or environHas(readProcFile(path / "environ"),
                            "XDG_RUNTIME_DIR=" & dir):
      result.add name & ": " & args.join(" ")

var failedStarts = 0
proc failedStartDir(): string =
  ## A runtime directory, not yet created, for a start meant to fail.
  inc failedStarts
  "/tmp/guienv-failed-start-" & $getCurrentProcessId() & "-" & $failedStarts

template withEnv(name, value: string; body: untyped) =
  let previous = getEnv(name)
  putEnv(name, value)
  try: body
  finally: putEnv(name, previous)

template checkFailedStartLeavesNothing(t: TargetEnvironment; dir: string) =
  ## `t.start()` raises by name, and nothing it launched survives it: no
  ## process names its runtime directory `dir`, and the directory is gone.
  let target = t
  expect EnvError:
    target.start()
  check not target.started
  checkpoint processesUsing(dir).join("\n")
  check processesUsing(dir).len == 0
  check not dirExists(dir)

let targetNames = getEnv("GUIENV_TARGETS", "sway,gnome").split(',')

suite "a target whose start fails leaves nothing behind":

  if "gnome" in targetNames:
    test "GNOME: the shell exits at once":
      # An existing file that is no GNOME Shell: the session bus is already
      # running when the shell is found not to start.
      let dir = failedStartDir()
      withEnv("GUI_ASSERT_GNOME_SHELL", findExe("false")):
        newGnomeTarget(640, 480, runtimeDir = dir).checkFailedStartLeavesNothing(dir)

    test "GNOME: the portals cannot be started":
      # The shell is up (and its bus, and what it activated) when the portal
      # frontend is found missing.
      let dir = failedStartDir()
      withEnv("GUI_ASSERT_XDG_DESKTOP_PORTAL", "/nonexistent/xdg-desktop-portal"):
        newGnomeTarget(640, 480, runtimeDir = dir).checkFailedStartLeavesNothing(dir)

  if "sway" in targetNames:
    test "sway: the portals cannot be started":
      # sway is up, on its session bus, when the portal frontend is found
      # missing.
      let dir = failedStartDir()
      withEnv("GUI_ASSERT_XDG_DESKTOP_PORTAL", "/nonexistent/xdg-desktop-portal"):
        newSwayTarget(640, 480, runtimeDir = dir).checkFailedStartLeavesNothing(dir)

if "gnome" in targetNames:
  suite "the headless GNOME target's drivers":

    test "GNOME Shell renders with the pinned mesa, never the host's driver directory":
      # Mutter needs an EGL and a GBM driver. They must come from the
      # packages GuiAssert pins, not from /run/opengl-driver (a NixOS host's
      # system drivers, and on any other host nothing, so the shell cannot
      # start there).
      let t = newGnomeTarget(640, 480)
      t.start()
      let dir = t.sessionEnv["XDG_RUNTIME_DIR"]
      var maps = ""
      for p in processesNaming(dir):
        # nixpkgs wraps the program, so it is told by its arguments.
        let args = readProcFile("/proc/" & $p.pid & "/cmdline").split('\0')
        if args.len > 1 and args[0].endsWith("gnome-shell") and "--headless" in args:
          maps = readProcFile("/proc/" & $p.pid & "/maps", 1 shl 24)
      t.stop()
      check maps.len > 0
      check "/run/opengl-driver" notin maps
      # Mesa's EGL vendor library or its GBM backend, from the mesa that
      # GuiAssert's shell wrapper (GUI_ASSERT_GNOME_SHELL) names. On a NixOS
      # host /run/opengl-driver resolves into the Nix store as well, so a
      # store path alone would not tell the pinned mesa from the host's.
      let wrapper = readFile(getEnv("GUI_ASSERT_GNOME_SHELL"))
      var mesa: seq[string]
      for line in maps.splitLines:
        let f = line.splitWhitespace
        if f.len >= 6 and f[5].startsWith("/nix/store/") and
            (f[5].endsWith("/libEGL_mesa.so.0.0.0") or f[5].endsWith("/gbm/dri_gbm.so")):
          mesa.add f[5].split('/')[0 .. 3].join("/")
      checkpoint mesa.join("\n")
      check mesa.len > 0
      for storeDir in mesa:
        check (storeDir & "/") in wrapper

suite "the private session bus":

  test "a client's request for the AT-SPI bus activates the pinned launcher":
    # GTK programs on the bus ask for `org.a11y.Bus`, and the bus activates
    # what its service directories name. That must be the launcher GuiAssert
    # pins (GUI_ASSERT_ATSPI_BUS_LAUNCHER), with its accessibility bus in the
    # session's runtime directory: the toolkit's own at-spi2-core launcher
    # runs a dbus-broker / dbus-daemon from a NixOS host's system path, and
    # answers `GetAddress` with an error elsewhere.
    let launcher = getEnv("GUI_ASSERT_ATSPI_BUS_LAUNCHER")
    check fileExists(launcher)
    let dir = createTempDir("guienv-", "", "/tmp")
    var env = newStringTable(modeCaseSensitive)
    env["XDG_RUNTIME_DIR"] = dir
    var bus = startSessionBus(dir, "test", env, withPortals = false)
    try:
      # Auto-started by the call, as a toolkit's request is.
      let (address, code) = bus.call(@["gdbus", "call", "--session", "-d", "org.a11y.Bus",
        "-o", "/org/a11y/bus", "-m", "org.a11y.Bus.GetAddress"])
      checkpoint address
      check code == 0
      check ("unix:path=" & dir & "/") in address
      let (owner, ocode) = bus.call(@["gdbus", "call", "--session", "-d",
        "org.freedesktop.DBus", "-o", "/org/freedesktop/DBus", "-m",
        "org.freedesktop.DBus.GetConnectionUnixProcessID", "org.a11y.Bus"])
      check ocode == 0
      let pid = owner.multiReplace(("(uint32 ", ""), (",)", "")).strip
      # The launcher's package (nixpkgs wraps the program in a script).
      let exe = expandSymlink("/proc/" & pid & "/exe")
      checkpoint exe
      check exe.startsWith(launcher.parentDir.parentDir & "/")
    finally:
      bus.stop()
      removeRuntimeTree(dir)
    check processesUsing(dir).len == 0

  test "no service is listed or started from the caller's data directories":
    # The bus must take its service directories from the session, never from
    # the environment it starts in. The standard session service directories
    # are `$XDG_DATA_HOME/dbus-1/services` (by default the user's
    # ~/.local/share) and each `$XDG_DATA_DIRS/dbus-1/services` (D-Bus
    # Specification, "Message Bus Starting Services"), and XDG_DATA_DIRS in
    # GuiAssert's dev shell ends with the host's /usr/share: a name only the
    # host provides would be started from a host program. A service file for
    # a name no package of the session provides is put in each, naming a
    # program that leaves a mark when it runs (and exits with an error, so a
    # bus that starts it answers at once); the bus must neither list the
    # name nor start it.
    let dir = createTempDir("guienv-", "", "/tmp")
    let host = createTempDir("guienv-host-", "", "/tmp")
    let mark = host / "started"
    let planted = [("data-dirs", "org.guiassert.test.HostDataDirs"),
                   ("data-home", "org.guiassert.test.HostDataHome")]
    for (sub, name) in planted:
      createDir(host / sub / "dbus-1" / "services")
      writeFile(host / sub / "dbus-1" / "services" / name & ".service",
        "[D-BUS Service]\nName=" & name & "\nExec=" & findExe("sh") &
        " -c 'echo " & name & " >> " & mark & "; exit 1'\n")
    var env = newStringTable(modeCaseSensitive)
    env["XDG_RUNTIME_DIR"] = dir
    env["XDG_DATA_DIRS"] = getEnv("XDG_DATA_DIRS", "/usr/local/share:/usr/share") &
                           ":" & host / "data-dirs"
    env["XDG_DATA_HOME"] = host / "data-home"
    var bus = startSessionBus(dir, "test", env, withPortals = false)
    try:
      let (names, code) = bus.call(@["gdbus", "call", "--session", "-d",
        "org.freedesktop.DBus", "-o", "/org/freedesktop/DBus", "-m",
        "org.freedesktop.DBus.ListActivatableNames"])
      checkpoint names
      check code == 0
      # Control: the list holds the session's own service, the pinned AT-SPI
      # bus launcher, so a name missing from it is missing from a real list.
      check "'org.a11y.Bus'" in names
      # The services of the packages the session runs, which GuiAssert's
      # shell names in GUI_ASSERT_DBUS_SERVICE_DIRS, stay activatable.
      for services in getEnv("GUI_ASSERT_DBUS_SERVICE_DIRS").split(':'):
        if services.len == 0: continue
        for file in walkFiles(services / "*.service"):
          for line in readFile(file).splitLines:
            if line.startsWith("Name="):
              check ("'" & line["Name=".len .. ^1].strip & "'") in names
      for (sub, name) in planted:
        check ("'" & name & "'") notin names
        let (reply, scode) = bus.call(@["gdbus", "call", "--session", "-d",
          "org.freedesktop.DBus", "-o", "/org/freedesktop/DBus", "-m",
          "org.freedesktop.DBus.StartServiceByName", name, "0"])
        checkpoint sub & ": " & reply
        check scode != 0
        check "org.freedesktop.DBus.Error.ServiceUnknown" in reply
      # StartServiceByName returns once a started program has exited, so a
      # program the bus ran has left its mark by now.
      checkpoint(if fileExists(mark): readFile(mark) else: "")
      check not fileExists(mark)
    finally:
      bus.stop()
      removeRuntimeTree(dir)
      removeDir(host)
    check processesUsing(dir).len == 0

  test "a service directory that does not exist fails the start by name":
    # GUI_ASSERT_DBUS_SERVICE_DIRS naming a directory that does not exist
    # is a wrong shell, not a bus that quietly activates less.
    let dir = createTempDir("guienv-", "", "/tmp")
    var env = newStringTable(modeCaseSensitive)
    env["XDG_RUNTIME_DIR"] = dir
    var bus: SessionBus
    var failure = ""
    withEnv("GUI_ASSERT_DBUS_SERVICE_DIRS", "/nonexistent/dbus-1/services"):
      try: bus = startSessionBus(dir, "test", env, withPortals = false)
      except OSError as e: failure = e.msg
    bus.stop()
    removeRuntimeTree(dir)
    checkpoint failure
    check "GUI_ASSERT_DBUS_SERVICE_DIRS names /nonexistent/dbus-1/services" in failure
    check processesUsing(dir).len == 0

if "sway" in targetNames:
  suite "the private session's portals":

    test "the portal frontend starts only once its GTK backend is on the bus":
      # A frontend that starts before its backend has taken its bus name
      # asks the bus to start the backend itself. The bus activates the
      # package's service file with the environment the bus daemon was
      # started with (the caller's, not the session's display), that copy
      # cannot open a display and exits, and the frontend then exports no
      # Settings at all ("No such interface org.freedesktop.portal.Settings").
      # On a loaded host the backend can take seconds to start. Here the
      # pinned backend is started 3 s late, by a wrapper kept beside its
      # portal definitions, and the caller's WAYLAND_DISPLAY names no display
      # in the session, as for the first session a process starts.
      let real = getEnv("GUI_ASSERT_XDG_DESKTOP_PORTAL_GTK")
      check fileExists(real)
      let fake = createTempDir("guienv-slow-gtk-", "", "/tmp")
      createDir(fake / "libexec")
      createSymlink(real.parentDir.parentDir / "share", fake / "share")
      let slow = fake / "libexec" / real.extractFilename
      writeFile(slow, "#!/bin/sh\nsleep 3\nexec " & quoteShell(real) & " \"$@\"\n")
      setFilePermissions(slow, {fpUserRead, fpUserWrite, fpUserExec})
      let t = newSwayTarget(640, 480)
      try:
        withEnv("GUI_ASSERT_XDG_DESKTOP_PORTAL_GTK", slow):
          withEnv("WAYLAND_DISPLAY", "no-such-display"):
            t.start()
        # `start` returns once the settings portal answers a read.
        check t.started
      except EnvError as e:
        checkpoint e.msg
        check false
      finally:
        t.stop()
        removeFile(fake / "share")
        removeDir(fake)
