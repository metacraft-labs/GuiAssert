## A private desktop session for a headless target.
##
## The application under test reads desktop settings the way it would on a
## real desktop: from `org.freedesktop.portal.Settings`, served by
## `xdg-desktop-portal` with its GTK backend, which reads GSettings. Here all
## three are private to the run:
##
##   * a `dbus-daemon --session` on a socket in the run's runtime directory;
##   * GSettings on the `keyfile` backend, under the run's `XDG_CONFIG_HOME`,
##     with the schemas pinned by GuiAssert's flake
##     (`GUI_ASSERT_GSETTINGS_SCHEMAS`);
##   * `xdg-desktop-portal-gtk` and `xdg-desktop-portal`, started directly
##     (not bus-activated), the frontend told to prefer the GTK backend;
##   * the AT-SPI bus, when a client asks for it, activated from the pinned
##     launcher (`GUI_ASSERT_ATSPI_BUS_LAUNCHER`, `privateBusArgs`);
##   * every other service the bus activates, from the service directories
##     of the packages the session runs (`GUI_ASSERT_DBUS_SERVICE_DIRS`,
##     `sessionServiceDirs`), never from the host's (`privateBusArgs`).
##
## Nothing on the host — its session bus, its dconf database, its portals,
## its D-Bus services — is read or written.
##
## Settings portal: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Settings.html

import std/[os, osproc, streams, strtabs, strutils, times]

type
  SessionBus* = object
    runtimeDir*: string
    configDir*: string
    env*: StringTableRef        ## what a client of the session needs
    processes: seq[Process]
    started*: bool

proc pathExists*(path: string): bool =
  ## Whether anything — a socket included — exists at `path`. `fileExists`
  ## is true for regular files only, and the session bus is a socket.
  try:
    discard getFileInfo(path, followSymlink = false)
    true
  except OSError:
    false

proc requireEnvPath(name: string): string =
  result = getEnv(name)
  if result.len == 0 or not (fileExists(result) or dirExists(result)):
    raise newException(OSError, name & " is not set to an existing path " &
                       "(run inside GuiAssert's `nix develop`)")

proc childEnv(bus: SessionBus): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): result[k] = v
  for k, v in bus.env: result[k] = v

proc launch*(bus: var SessionBus; exe: string; args: seq[string]; log: string) =
  ## Start a long-running member of the session; `stop` ends it.
  let p = startProcess("/bin/sh", args = @["-c",
    "exec " & quoteShellCommand(@[exe] & args) & " >" & quoteShell(log) & " 2>&1"],
    env = bus.childEnv, options = {})
  bus.processes.add p

proc call*(bus: SessionBus; args: seq[string]): (string, int) =
  ## Run a command as a client of this session (its bus, its settings).
  let p = startProcess(args[0], args = args[1 .. ^1], env = bus.childEnv,
                       options = {poUsePath, poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (output, code)

proc readSetting*(bus: SessionBus; namespace, key: string): (string, int) =
  ## Read a setting THROUGH THE PORTAL, as an application does.
  bus.call(@["gdbus", "call", "--session", "-d", "org.freedesktop.portal.Desktop",
             "-o", "/org/freedesktop/portal/desktop",
             "-m", "org.freedesktop.portal.Settings.ReadOne", namespace, key])

proc gsettings*(bus: SessionBus; args: varargs[string]): string =
  let (output, code) = bus.call(@["gsettings"] & @args)
  if code != 0:
    raise newException(OSError, "gsettings " & args.join(" ") & ": " & output.strip())
  output.strip()

proc sessionBusArgs*(dbusDaemon: string): seq[string] =
  ## How to make `dbusDaemon` a session bus: its own package's
  ## `share/dbus-1/session.conf` when it has one (dbus-daemon(1)
  ## `--config-file`), else `--session`, which reads the configuration under
  ## the sysconfdir it was built with: `/etc/dbus-1/session.conf`, which a
  ## host without a system D-Bus installation (a Nix build sandbox, a
  ## minimal container) does not have.
  let conf = dbusDaemon.parentDir.parentDir / "share" / "dbus-1" / "session.conf"
  if dbusDaemon.len > 0 and fileExists(conf): @["--config-file=" & conf]
  else: @["--session"]

proc xmlEscape(s: string): string =
  ## `s` as XML character data.
  for c in s:
    case c
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    else: result.add c

const sessionLimits = [
  ("max_incoming_bytes", "1000000000"), ("max_incoming_unix_fds", "250000000"),
  ("max_outgoing_bytes", "1000000000"), ("max_outgoing_unix_fds", "250000000"),
  ("max_message_size", "1000000000"), ("service_start_timeout", "120000"),
  ("auth_timeout", "240000"), ("pending_fd_timeout", "150000"),
  ("max_completed_connections", "100000"), ("max_incomplete_connections", "10000"),
  ("max_connections_per_user", "100000"), ("max_pending_service_starts", "10000"),
  ("max_names_per_connection", "50000"), ("max_match_rules_per_connection", "50000"),
  ("max_replies_per_connection", "50000")]
  ## The limits of dbus's own session configuration (`share/dbus-1/session.conf`,
  ## dbus 1.14): out of reach, as for a bus that runs as its only user, not
  ## the daemon's built-in defaults, which are a system bus's.

proc sessionServiceDirs*(): seq[string] =
  ## The service directories named by `GUI_ASSERT_DBUS_SERVICE_DIRS`
  ## (`:`-separated): those of the packages the session runs, whose
  ## programs activate the package's own services. GuiAssert's flake names
  ## the portal frontend's (its permission store and document portal) and
  ## its GTK backend's and, in the dev shell, the wlroots backend's and GNOME
  ## Shell's (its notification, screencast and calendar services). Unset,
  ## the bus activates only the AT-SPI bus launcher (`privateBusArgs`).
  ## Raises `OSError` naming an entry that is not an absolute path to a
  ## directory.
  for dir in getEnv("GUI_ASSERT_DBUS_SERVICE_DIRS").split(':'):
    if dir.len == 0: continue
    if not dir.isAbsolute or not dirExists(dir):
      raise newException(OSError, "GUI_ASSERT_DBUS_SERVICE_DIRS names " & dir &
                         ", which is not an absolute path to a directory")
    result.add dir

proc privateBusArgs*(runtimeDir, address, launcher: string;
                     serviceDirs: openArray[string]): seq[string] =
  ## How to start a `dbus-daemon` as the session's private bus, listening on
  ## `address`: with a configuration of its own, written under `runtimeDir`,
  ## that names every directory the bus activates services from.
  ##
  ## The bus activates what its service directories name, the first
  ## directory that names a service winning (D-Bus Specification, "Message
  ## Bus Starting Services"; dbus-daemon(1), `<servicedir>`). dbus's own
  ## `session.conf` names the standard session service directories
  ## (`<standard_session_servicedirs/>`), which the daemon takes from the
  ## environment it starts in: `$XDG_DATA_HOME/dbus-1/services` (by default
  ## the user's ~/.local/share) and each `$XDG_DATA_DIRS/dbus-1/services`,
  ## and XDG_DATA_DIRS in GuiAssert's dev shell ends with the host's
  ## /usr/share. A name that only the host provides would be started from
  ## the host's program. It also includes the host's /etc/dbus-1
  ## configuration, which can name more. So that file is not included: this
  ## configuration has its bus type, authentication, policy and limits, and
  ## names, in order,
  ##
  ##   * with `launcher`, a service directory under `runtimeDir` naming it
  ##     for `org.a11y.Bus`, the AT-SPI bus launcher. A GTK program on the
  ##     bus (the GTK portal backend, GNOME Shell) asks for that name as it
  ##     starts. nixpkgs builds at-spi2-core's own launcher to run its
  ##     accessibility bus with `/run/current-system/sw/bin/dbus-broker-launch`
  ##     (or `dbus-daemon`), a path only a NixOS host has; elsewhere it owns
  ##     the name but answers every `GetAddress` with an error, and no other
  ##     launcher can then take the name;
  ##   * `serviceDirs` (`sessionServiceDirs`).
  ##
  ## https://dbus.freedesktop.org/doc/dbus-specification.html#message-bus-starting-services
  ## https://dbus.freedesktop.org/doc/dbus-daemon.1.html
  let config = runtimeDir / "bus-config"
  createDir(config)
  var dirs: seq[string]
  if launcher.len > 0:
    let services = config / "services"
    createDir(services)
    writeFile(services / "org.a11y.Bus.service",
              "[D-BUS Service]\nName=org.a11y.Bus\nExec=" & launcher & "\n")
    dirs.add services
  dirs.add serviceDirs
  var conf = "<!DOCTYPE busconfig PUBLIC \"-//freedesktop//DTD D-Bus Bus " &
    "Configuration 1.0//EN\"\n \"http://www.freedesktop.org/standards/dbus/1.0/" &
    "busconfig.dtd\">\n<busconfig>\n  <type>session</type>\n  <keep_umask/>\n" &
    "  <listen>" & xmlEscape(address) & "</listen>\n  <auth>EXTERNAL</auth>\n"
  for dir in dirs:
    conf.add "  <servicedir>" & xmlEscape(dir) & "</servicedir>\n"
  conf.add "  <policy context=\"default\">\n" &
    "    <allow send_destination=\"*\" eavesdrop=\"true\"/>\n" &
    "    <allow eavesdrop=\"true\"/>\n    <allow own=\"*\"/>\n  </policy>\n"
  for (name, value) in sessionLimits:
    conf.add "  <limit name=\"" & name & "\">" & value & "</limit>\n"
  conf.add "</busconfig>\n"
  writeFile(config / "session.conf", conf)
  @["--config-file=" & config / "session.conf"]

const gtkPortalBusName = "org.freedesktop.impl.portal.desktop.gtk"
  ## The GTK backend's bus name (`DBusName` in xdg-desktop-portal-gtk's
  ## `gtk.portal`).

proc startPortals*(bus: var SessionBus; displayEnv: StringTableRef)
proc stop*(bus: var SessionBus)

proc startSessionBus*(runtimeDir, desktopName: string;
                      displayEnv: StringTableRef; withPortals = true;
                      extraEnv: openArray[(string, string)] = []): SessionBus =
  ## Start the bus and, with `withPortals`, the portal stack. `displayEnv`
  ## is the compositor's (`WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR`); the GTK
  ## backend is a GTK program and needs a display, so a compositor that
  ## itself needs the bus (GNOME Shell) starts the bus first and the portals
  ## (`startPortals`) once it is up. `extraEnv` is laid over the session's
  ## environment. Raises `OSError` naming what failed.
  let portalGtk = requireEnvPath("GUI_ASSERT_XDG_DESKTOP_PORTAL_GTK")
  let schemas = requireEnvPath("GUI_ASSERT_GSETTINGS_SCHEMAS")
  let serviceDirs = sessionServiceDirs()
  result.runtimeDir = runtimeDir
  result.configDir = runtimeDir / "config"
  createDir(result.configDir / "xdg-desktop-portal")
  # The frontend picks a backend per interface from portals.conf; GTK is the
  # one that implements Settings over GSettings.
  writeFile(result.configDir / "xdg-desktop-portal" / "portals.conf",
            "[preferred]\ndefault=gtk\n")
  let busSocket = runtimeDir / "bus"
  result.env = newStringTable(modeCaseSensitive)
  for k, v in displayEnv: result.env[k] = v
  result.env["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=" & busSocket
  result.env["GSETTINGS_BACKEND"] = "keyfile"
  result.env["GSETTINGS_SCHEMA_DIR"] = schemas
  result.env["XDG_CONFIG_HOME"] = result.configDir
  result.env["XDG_CURRENT_DESKTOP"] = desktopName
  # Where the frontend finds the backend's `gtk.portal` definition.
  result.env["XDG_DESKTOP_PORTAL_DIR"] =
    portalGtk.parentDir.parentDir / "share" / "xdg-desktop-portal" / "portals"
  # GIO must not reach for the host's gvfs or dconf.
  result.env["GIO_USE_VFS"] = "local"
  result.env["GTK_USE_PORTAL"] = "0"
  for (k, v) in extraEnv: result.env[k] = v

  let dbusDaemon = findExe("dbus-daemon")
  # The AT-SPI bus launcher a client's activation runs (`privateBusArgs`):
  # the pinned one, when GuiAssert's shell or package names it.
  let launcher = getEnv("GUI_ASSERT_ATSPI_BUS_LAUNCHER")
  let address = "unix:path=" & busSocket
  let busArgs = privateBusArgs(runtimeDir, address,
                               if fileExists(launcher): launcher else: "",
                               serviceDirs)
  result.launch(dbusDaemon, busArgs & @["--nofork", "--address=" & address],
                runtimeDir / "dbus.log")
  let deadline = epochTime() + 5
  while not pathExists(busSocket):
    if epochTime() > deadline:
      let log = readFile(runtimeDir / "dbus.log")
      # The caller never receives this bus, so it is stopped here.
      result.stop()
      raise newException(OSError, "the private session bus did not start: " & log)
    sleep(20)
  result.started = true
  if withPortals:
    try: result.startPortals(displayEnv)
    except OSError:
      result.stop()
      raise

proc startPortals*(bus: var SessionBus; displayEnv: StringTableRef) =
  ## The portal stack, on a bus `startSessionBus` started: the GTK backend
  ## (it implements Settings over GSettings) and the frontend, which is told
  ## to prefer it. Ready when the frontend answers a Settings read.
  let portal = requireEnvPath("GUI_ASSERT_XDG_DESKTOP_PORTAL")
  let portalGtk = requireEnvPath("GUI_ASSERT_XDG_DESKTOP_PORTAL_GTK")
  for k, v in displayEnv: bus.env[k] = v
  bus.launch(portalGtk, @["--replace"], bus.runtimeDir / "portal-gtk.log")
  # The frontend only once the backend owns its bus name (`DBusName` in the
  # backend's `gtk.portal`). A frontend that starts first asks the bus to
  # start the backend itself; the bus activates the package's service file
  # with the environment the bus daemon was started with, not the session's
  # display, that copy exits, and the frontend then never exports Settings
  # ("No such interface org.freedesktop.portal.Settings"). On a loaded host
  # the backend can take seconds to reach the bus.
  let backendDeadline = epochTime() + 15
  while true:
    let (owned, code) = bus.call(@["gdbus", "call", "--session", "-d",
      "org.freedesktop.DBus", "-o", "/org/freedesktop/DBus", "-m",
      "org.freedesktop.DBus.NameHasOwner", gtkPortalBusName])
    if code == 0 and owned.strip == "(true,)": break
    if epochTime() > backendDeadline:
      let log = try: readFile(bus.runtimeDir / "portal-gtk.log").strip except IOError: ""
      raise newException(OSError, "the GTK portal backend did not take its bus name " &
                         gtkPortalBusName & " in 15 s: " & log)
    sleep(50)
  bus.launch(portal, @["--replace"], bus.runtimeDir / "portal.log")
  let deadline = epochTime() + 15
  while true:
    let (output, code) = bus.readSetting("org.gnome.desktop.wm.preferences",
                                         "button-layout")
    if code == 0: break
    if epochTime() > deadline:
      raise newException(OSError, "the settings portal did not answer: " &
                         output.strip())
    sleep(100)

proc attachedSessionBus*(): SessionBus =
  ## The session this process already belongs to — the developer's own, or
  ## one a target started — for a target that attaches instead of starting
  ## one. Nothing is started, and `stop` stops nothing.
  result.env = newStringTable(modeCaseSensitive)
  for k in ["DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR", "WAYLAND_DISPLAY",
            "SWAYSOCK", "GSETTINGS_BACKEND", "GSETTINGS_SCHEMA_DIR",
            "XDG_CONFIG_HOME", "XDG_DATA_DIRS", "XDG_CURRENT_DESKTOP",
            "XDG_DESKTOP_PORTAL_DIR"]:
    if existsEnv(k): result.env[k] = getEnv(k)
  result.started = true

proc stop*(bus: var SessionBus) =
  for p in bus.processes:
    try:
      if p.running:
        p.terminate()
        let deadline = epochTime() + 2
        while p.running and epochTime() < deadline: sleep(20)
        if p.running: p.kill()
      p.close()
    except OSError: discard
  bus.processes.setLen 0
  # A bus that never started (a default `SessionBus`) has no directory.
  if bus.runtimeDir.len == 0:
    bus.started = false
    return
  # xdg-desktop-portal mounts the document portal's FUSE filesystem under
  # the runtime directory; it must be unmounted before the directory can go.
  for mount in ["doc"]:
    let path = bus.runtimeDir / mount
    if dirExists(path):
      discard execCmdEx(quoteShellCommand(["fusermount", "-uz", path]))
  bus.started = false
