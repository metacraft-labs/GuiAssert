## The `linux-sway` session backend (spec §6.3, GS10): a private headless
## sway (`WLR_BACKENDS=headless`), started by the session host through the
## existing desktop-environment target (`desktop_env/sway`): its own runtime
## directory under /tmp, its own session bus with the settings portal
## (`desktop_env/session_bus`), one headless output of the requested mode
## and scale, no Xwayland. The shared lifecycle, the AT-SPI bus and the
## environment contract are `linux_private`'s.
##
## The session's verbs select `linux-wlr` (capture), `linux-atspi` (tree)
## and `linux-wlr-virtual` (input) unless the caller selects others
## (spec §3.4 rule 5). `--width` / `--height` are the output's mode in
## pixels; with `--scale S` its logical size, which the session's display
## reports and desktop coordinates use, is the mode divided by S.
##
## **VNC** (`--vnc`): `wayvnc` (https://github.com/any1/wayvnc, wayvnc(1))
## serves the headless output, bound to 127.0.0.1 on a free port, with an
## empty configuration file (`-C`, so no user configuration enables
## anything else) and no authentication: the contract's `Session.vnc` is
## `{host, port}` and carries no credential, so the endpoint is reachable by
## any local user, never from another host. The start fails unless
## `linux_private.waitVncListening` sees wayvnc itself listening there and
## only there, greeting with an RFB banner (RFC 6143 §7.1.1).
##
## **Owner-only VNC** (`--vnc-socket`, contract 1.1, spec §6.5): wayvnc
## `--unix-socket` on `vnc.sock` in the session's 0700 runtime directory,
## with no TCP listener; `linux_private.waitVncSocketListening` checks it.
##
## wayvnc captures the output only while a client is connected: it stops
## when its last client leaves, and answers the next client's first
## request from the frame it captured before that, while its new capture
## is still under way (measured 2026-12-10, wayvnc 0.9.1 / neatvnc 0.9.5:
## a viewer reconnecting over the socket got that stale frame, black,
## after a window had mapped, for as long as each connection was shorter
## than a capture). So that a viewer that connects or reconnects sees what
## the consumer drives (§6.5), the session host holds one client of its
## own on the socket for the session's lifetime (`VncWatch`): wayvnc keeps
## capturing and its framebuffer is the session's current frame. The
## start waits for wayvnc's first capture through it, so a viewer never
## gets wayvnc's placeholder. The client is shared (RFC 6143 §7.3.1), so a
## viewer's connection never ends it unless the viewer asks for exclusive
## access; then the host connects again.

import std/[nativesockets, net, options, os, osproc, posix, strtabs, tables]

import ../../core/desktop_types
import ../../[cancel, desktop_env]
import ../../desktop_env/sway
import ./[linux_host, linux_private]

const
  linuxSwaySessionName* = "linux-sway"
    ## The backend's contract name.
  vncAttempts = 3
    ## Free ports tried for wayvnc (another process may take one first).
  vncStartMs = 10_000
  vncWatchRetryMs = 1_000
    ## How often the host connects its own client again when wayvnc ended
    ## it (a viewer that asked for exclusive access).
  vncWatchConnectMs = 500
    ## The bound of one such connection, while the host supervises.
  rfbMaxSide = 16384

proc swayPreflight(env: Table[string, string], vnc: bool) =
  ## What a sway session needs, checked before anything is started.
  for tool in ["sway", "swaymsg", "dbus-daemon"]:
    discard requireOnPath(linuxSwaySessionName, env, tool)
  for v in ["GUI_ASSERT_XDG_DESKTOP_PORTAL", "GUI_ASSERT_XDG_DESKTOP_PORTAL_GTK",
            "GUI_ASSERT_GSETTINGS_SCHEMAS"]:
    discard requireEnvFile(linuxSwaySessionName, env, v)
  requireAtspiLauncher(linuxSwaySessionName, env)
  if vnc: discard requireOnPath(linuxSwaySessionName, env, "wayvnc")

proc startWayvnc(env: OrderedTable[string, string], runtimeDir: string):
    tuple[process: Process, port: int] =
  ## wayvnc on 127.0.0.1 (module doc). Raises naming what failed.
  let exe = findExe("wayvnc")
  if exe.len == 0: raise newException(OSError, "wayvnc is not on the PATH")
  let config = runtimeDir / "wayvnc.config"
  writeFile(config, "")
  var why = ""
  for attempt in 1 .. vncAttempts:
    let port = freeLoopbackPort()
    let log = runtimeDir / "wayvnc.log"
    let p = launchLogged(childEnv(env, baseEnvUnset), exe,
                         @["-C", config, "-o", "HEADLESS-1", "127.0.0.1", $port], log)
    let pid = p.processID
    why = waitVncListening(pid, proc (): bool = p.running, port,
                           monoNowNs() + int64(vncStartMs) * 1_000_000)
    if why.len == 0: return (p, port)
    why.add ": " & logTail(log)
    stopProcess(p)
  raise newException(OSError, why)

type
  VncWatch = ref object
    ## The session host's own client of wayvnc's socket (module doc).
    path: string
    sock: Socket                 ## nil while not connected
    lastTryNs: int64             ## the last connection attempt

proc readExactly(s: Socket, n: int, deadlineNs: int64): string =
  ## `n` bytes from `s` by `deadlineNs`; raises when the server closes the
  ## connection or the deadline passes.
  while result.len < n:
    let left = int((deadlineNs - monoNowNs()) div 1_000_000)
    if left <= 0:
      raise newException(OSError, "wayvnc sent " & $result.len & " of " & $n &
                                  " bytes in time")
    let chunk = s.recv(min(n - result.len, 1 shl 20), left)
    if chunk.len == 0: raise newException(OSError, "wayvnc closed the connection")
    result.add chunk

proc put(s: Socket, data: string) =
  ## Send `data`; raises when the server has gone (not `net.send`, which on
  ## a Unix socket retries a closed peer's EPIPE forever).
  if not s.trySend(data): raise newException(OSError, "wayvnc closed the connection")

proc be16(v: int): string = char((v shr 8) and 0xFF) & char(v and 0xFF)
proc u16(s: string, i: int): int = (ord(s[i]) shl 8) or ord(s[i + 1])
proc u32(s: string, i: int): int =
  (ord(s[i]) shl 24) or (ord(s[i + 1]) shl 16) or (ord(s[i + 2]) shl 8) or ord(s[i + 3])

proc rfbConnect(path: string, firstFrame: bool, deadlineNs: int64): Socket =
  ## A shared RFB client of the server on the Unix socket `path` (RFC 6143:
  ## ProtocolVersion 3.8 §7.1.1, security None §7.1.2-3, ClientInit with the
  ## shared flag §7.3.1, ServerInit §7.3.2). With `firstFrame` it then asks
  ## for an incremental update (§7.5.3) of a 32-bit Raw framebuffer
  ## (§7.5.1-2) and waits for the update (§7.6.1): a new client starts with
  ## nothing to update, so it is the server's next captured frame. Raises
  ## naming what failed.
  # Unbuffered: `drained` reads the descriptor itself.
  let s = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, Protocol.IPPROTO_IP,
                    buffered = false)
  try:
    s.connectUnix(path)
    if not isRfbBanner(s.readExactly(12, deadlineNs)):
      raise newException(OSError, "wayvnc sent no RFB banner")
    s.put("RFB 003.008\n")
    let n = ord(s.readExactly(1, deadlineNs)[0])
    if n == 0: raise newException(OSError, "wayvnc refused the session's own client")
    if '\x01' notin s.readExactly(n, deadlineNs):
      raise newException(OSError, "wayvnc offers no None security type")
    s.put("\x01")
    if u32(s.readExactly(4, deadlineNs), 0) != 0:
      raise newException(OSError, "wayvnc failed the None security type")
    s.put("\x01")                                   # ClientInit: shared
    let init = s.readExactly(24, deadlineNs)
    let (w, h) = (u16(init, 0), u16(init, 2))
    if w <= 0 or h <= 0 or w > rfbMaxSide or h > rfbMaxSide:
      raise newException(OSError, "wayvnc reports a framebuffer of " & $w & "x" & $h)
    discard s.readExactly(min(u32(init, 20), 4096), deadlineNs)
    if firstFrame:
      # 32 bpp, depth 24, little-endian, true colour, 8 bits per channel.
      s.put("\x00\x00\x00\x00" & "\x20\x18\x00\x01" & be16(255) & be16(255) & be16(255) &
            "\x10\x08\x00" & "\x00\x00\x00")
      s.put("\x02\x00" & be16(1) & "\x00\x00\x00\x00")  # SetEncodings: Raw
      s.put("\x03\x01" & be16(0) & be16(0) & be16(w) & be16(h))
      var updated = false
      while not updated:
        case ord(s.readExactly(1, deadlineNs)[0])
        of 0:                                         # FramebufferUpdate
          let rects = u16(s.readExactly(3, deadlineNs), 1)
          for _ in 1 .. rects:
            let r = s.readExactly(12, deadlineNs)
            let (x, y, rw, rh) = (u16(r, 0), u16(r, 2), u16(r, 4), u16(r, 6))
            if u32(r, 8) != 0 or x + rw > w or y + rh > h:
              raise newException(OSError, "wayvnc sent a rectangle this client did not ask for")
            discard s.readExactly(rw * rh * 4, deadlineNs)
          updated = true
        of 1:                                         # SetColorMapEntries
          discard s.readExactly(u16(s.readExactly(5, deadlineNs), 3) * 6, deadlineNs)
        of 2: discard                                 # Bell
        of 3:                                         # ServerCutText
          discard s.readExactly(min(u32(s.readExactly(7, deadlineNs), 3), 1 shl 20),
                                deadlineNs)
        else: raise newException(OSError, "wayvnc sent an unknown message")
    result = s
  except CatchableError:
    s.close()
    raise

var msgDontWait {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}: cint

proc drained(s: Socket): bool =
  ## Read and drop what the server sent the host's client since the last
  ## time (it asks for nothing after the first frame, but the server may
  ## send a bell or its clipboard unasked). False when the server closed
  ## the connection.
  var buf = newString(1 shl 16)
  while true:
    let got = posix.recv(s.getFd, addr buf[0], buf.len, msgDontWait)
    if got > 0: continue
    if got == 0: return false
    let err = osLastError()
    return err.int32 == EAGAIN or err.int32 == EWOULDBLOCK or err.int32 == EINTR

proc close(w: VncWatch) =
  ## Close the client's connection, if any; never raises.
  if w != nil and w.sock != nil:
    try: w.sock.close()
    except CatchableError: discard
    w.sock = nil

proc keep(w: VncWatch) =
  ## While the host supervises: keep the client connected (module doc). A
  ## connection wayvnc ended is made again, at most once per
  ## `vncWatchRetryMs`; a failed attempt is retried then. Never raises.
  if w.sock != nil and not w.sock.drained:
    w.close()
  if w.sock == nil and monoNowNs() - w.lastTryNs >= int64(vncWatchRetryMs) * 1_000_000:
    w.lastTryNs = monoNowNs()
    try: w.sock = rfbConnect(w.path, firstFrame = false,
                             monoNowNs() + int64(vncWatchConnectMs) * 1_000_000)
    except CatchableError: discard

proc startWayvncSocket(env: OrderedTable[string, string], runtimeDir: string):
    tuple[process: Process, watch: VncWatch] =
  ## wayvnc on the session's owner-only Unix socket, and the host's own
  ## client of it, connected once wayvnc has captured its first frame
  ## (module doc). Raises naming what failed.
  let exe = findExe("wayvnc")
  if exe.len == 0: raise newException(OSError, "wayvnc is not on the PATH")
  let config = runtimeDir / "wayvnc.config"
  writeFile(config, "")
  let path = vncSocketPath(runtimeDir)
  let log = runtimeDir / "wayvnc.log"
  let p = launchLogged(childEnv(env, baseEnvUnset), exe,
                       @["-C", config, "-o", "HEADLESS-1", "--unix-socket", path], log)
  let deadlineNs = monoNowNs() + int64(vncStartMs) * 1_000_000
  var why = waitVncSocketListening(p.processID, proc (): bool = p.running, path, deadlineNs)
  if why.len == 0:
    try:
      let w = VncWatch(path: path, lastTryNs: monoNowNs())
      w.sock = rfbConnect(path, firstFrame = true, deadlineNs)
      return (p, w)
    except CatchableError as e:
      why = "the session's own VNC client got no frame: " & e.msg
  stopProcess(p)
  raise newException(OSError, why & ": " & logTail(log))

proc swayHostStart(spec: HostSpec): ServerRun =
  ## In the session host: the target, then wayvnc when asked.
  # The host ends the session's processes by its tag (`linux_private`);
  # clients started into the session are not the target's to end.
  let t = newSwayTarget(spec.width, spec.height, scale = spec.scale,
                        runtimeDir = spec.runtimeDir, endClients = false)
  # The session's own plumbing (the settings portal's GTK backend, the
  # bar) does not register on the AT-SPI bus: `apps` of a fresh session then
  # lists what was started into it, not the session's machinery.
  # `NO_AT_BRIDGE` is never in `Session.env` (it is in `envUnset`).
  putEnv("NO_AT_BRIDGE", "1")
  try:
    t.start()
  except CatchableError:
    # A start that failed part way stops what it started (and removes its
    # runtime directory) before the failure is reported.
    try: t.stop()
    except CatchableError: discard
    raise
  finally:
    delEnv("NO_AT_BRIDGE")
  var env = initOrderedTable[string, string]()
  for k, v in t.sessionEnv: env[k] = v
  env["XDG_SESSION_TYPE"] = "wayland"
  result.env = env
  result.runtimeDir = env.getOrDefault("XDG_RUNTIME_DIR", "")
  var vnc: Process = nil
  var watch: VncWatch = nil
  if spec.vnc or spec.vncSocket:
    try:
      if spec.vncSocket:
        (vnc, watch) = startWayvncSocket(env, result.runtimeDir)
        result.vncSocket = some(vncSocketPath(result.runtimeDir))
      else:
        let (p, port) = startWayvnc(env, result.runtimeDir)
        vnc = p
        result.vnc = some(VncEndpoint(host: "127.0.0.1", port: port))
    except CatchableError:
      try: t.stop()
      except CatchableError: discard
      raise
  var plain = initTable[string, string]()
  for k, v in env: plain[k] = v
  let swaySock = env.getOrDefault("SWAYSOCK", "")
  result.alive = proc (): string =
    # The compositor answers on both its Wayland and its IPC socket.
    if not displayAnswers(plain).ok or not unixSocketAnswers(swaySock):
      return "compositor-exited"
    if vnc != nil and not vnc.running: return "vnc-exited"
    if watch != nil: watch.keep()
    ""
  result.stop = proc () =
    watch.close()
    stopProcess(vnc)
    try: t.stop()
    except CatchableError: discard

proc linuxSwayServer*(): PrivateServer =
  ## The `linux-sway` server for `linux_private`.
  PrivateServer(name: linuxSwaySessionName, idPrefix: "sway",
    backends: SessionBackends(capture: "linux-wlr", tree: "linux-atspi",
                              input: "linux-wlr-virtual"),
    supportsVnc: true, supportsScale: true,
    preflight: swayPreflight, hostStart: swayHostStart)
