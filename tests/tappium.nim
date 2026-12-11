## Appium WebDriver client tests.
##
## The default suite runs against an in-process mock HTTP server (built
## from `std/net` sockets) running on a worker thread. The mock records
## every request the client makes so we can assert on the exact
## request shape (method, URL path, body) without requiring the user
## to have a real Appium server running.
##
## A second suite, gated behind `-d:appiumLive`, talks to a real Appium
## server at `$APPIUM_URL` (or `http://127.0.0.1:4723` by default).

import std/[atomics, json, monotimes, nativesockets, net, options, os, strutils,
            times, unittest]
import ../src/gui_assert/appium

# ---------------------------------------------------------------------------
# Capability shape — pure, no I/O
# ---------------------------------------------------------------------------

suite "appium capability rendering":

  test "Mac2 caps produce vendor-prefixed alwaysMatch":
    let caps = AppiumCapabilities(
      automationName: "Mac2",
      bundleId: some("com.apple.Terminal"),
      arguments: @["--login"])
    let body = newSessionRequestBody(caps)
    let always = body["capabilities"]["alwaysMatch"]
    check always["platformName"].getStr == "mac"
    check always["appium:automationName"].getStr == "Mac2"
    check always["appium:bundleId"].getStr == "com.apple.Terminal"
    check always["appium:arguments"].kind == JArray
    check always["appium:arguments"][0].getStr == "--login"

  test "Chromium caps include debuggerAddress under goog:chromeOptions":
    let caps = AppiumCapabilities(
      automationName: "Chromium",
      debuggerAddress: some("127.0.0.1:9223"))
    let body = newSessionRequestBody(caps)
    let always = body["capabilities"]["alwaysMatch"]
    check always["appium:automationName"].getStr == "Chromium"
    check always["goog:chromeOptions"]["debuggerAddress"].getStr ==
      "127.0.0.1:9223"

# ---------------------------------------------------------------------------
# Mock HTTP server on a background thread.
# We deliberately avoid `std/asynchttpserver`: the client uses the
# synchronous `httpclient` API, and mixing the two in the same thread
# deadlocks (the async accept loop never runs while the sync client
# blocks waiting for a response). A dedicated worker thread that
# speaks raw HTTP is simpler and sidesteps the issue.
# ---------------------------------------------------------------------------

type
  Recorded* = object
    verb*: string
    path*: string
    body*: string

  MockState = object
    sock: Socket
    port: int
    wakePort: int
      ## Where stopMockServer's wake connection goes: the listener's own
      ## port. The failed-wake control points it at an unused port.
    requests: seq[Recorded]
    stopping: Atomic[bool]
    received: Atomic[int]
      ## Bytes the worker has read from its clients, so a test can wait until
      ## the worker has read all a client sent and is waiting for more.

  MockStopping = object of CatchableError
    ## `stopping` was set while the worker waited on an accepted client.

var mockState {.threadvar.}: ptr MockState

proc awaitClient(state: ptr MockState, client: Socket, write = false) =
  ## The stopping boundary of an accepted client, the same 100 ms poll as
  ## the listener's: returns once the next recv, or with `write` the
  ## response, will not block, and raises MockStopping once `stopping` is
  ## set. So a client that sends half a request and stays connected cannot
  ## hold the worker. The client socket is unbuffered (see startMockServer),
  ## so every byte not yet read is one the poll can see.
  while not state[].stopping.load():
    var fds = @[client.getFd()]
    let ready =
      if write: selectWrite(fds, timeout = 100)
      else: selectRead(fds, timeout = 100)
    if ready < 0:
      raiseOSError(osLastError())
    if ready == 0 or state[].stopping.load():
      continue
    return
  raise newException(MockStopping, "the mock server is stopping")

proc readLineSocket(state: ptr MockState, client: Socket): string =
  ## Read a single CRLF-terminated line from the socket.
  result = ""
  while true:
    var ch: char
    awaitClient(state, client)
    let n = client.recv(addr ch, 1)
    if n <= 0:
      return
    result.add ch
    state[].received.atomicInc()
    if result.endsWith("\r\n"):
      return

proc recvExact(state: ptr MockState, client: Socket, n: int): string =
  result = ""
  while result.len < n:
    var buf = newString(n - result.len)
    awaitClient(state, client)
    let got = client.recv(buf.cstring, buf.len)
    if got <= 0:
      return
    result.add buf[0 ..< got]
    state[].received.atomicInc(got)

proc handleClient(state: ptr MockState, client: Socket) =
  ## Parse one HTTP/1.1 request and respond.  Keeps things minimal —
  ## just enough to record what the Appium client puts on the wire.
  let requestLine = readLineSocket(state, client).strip()
  if requestLine.len == 0:
    client.close()
    return
  let parts = requestLine.splitWhitespace()
  if parts.len < 2:
    client.close()
    return
  let verb = parts[0]
  let path = parts[1]
  var contentLength = 0
  while true:
    let header = readLineSocket(state, client)
    let trimmed = header.strip()
    if trimmed.len == 0:
      break
    if trimmed.toLowerAscii().startsWith("content-length:"):
      let v = trimmed.split(':')[1].strip()
      try: contentLength = parseInt(v) except ValueError: discard
  let body =
    if contentLength > 0: recvExact(state, client, contentLength)
    else: ""
  state[].requests.add Recorded(verb: verb, path: path, body: body)

  var status = "200 OK"
  var respBody = """{"value":null}"""
  if path == "/session" and verb == "POST":
    respBody = """{"value":{"sessionId":"mock-sess-1","capabilities":{}}}"""
  elif path.endsWith("/element") and verb == "POST":
    respBody = """{"value":{"element-6066-11e4-a52e-4f735466cecf":"elem-42"}}"""
  elif (path.endsWith("/click") or path.endsWith("/value") or
        path.endsWith("/execute/sync")) and verb == "POST":
    respBody = """{"value":null}"""
  elif verb == "DELETE" and path.startsWith("/session/"):
    respBody = """{"value":null}"""

  let response = "HTTP/1.1 " & status & "\r\n" &
                 "Content-Type: application/json\r\n" &
                 "Content-Length: " & $respBody.len & "\r\n" &
                 "Connection: close\r\n\r\n" & respBody
  awaitClient(state, client, write = true)
  client.send(response)
  client.close()

proc mockServerThread(state: ptr MockState) {.thread.} =
  while not state[].stopping.load():
    try:
      # Poll only the owned listener so a failed wake connection still permits
      # cleanup. This does not bound or shorten any protocol assertion.
      var readable = @[state[].sock.getFd()]
      let ready = selectRead(readable, timeout = 100)
      if ready < 0:
        raiseOSError(osLastError())
      if ready == 0 or state[].stopping.load():
        continue
      var client: Socket
      state[].sock.accept(client)
      try:
        handleClient(state, client)
      except MockStopping:
        client.close() # stopping: leave without answering
    except OSError:
      break

proc pickFreePort(): int =
  let s = newSocket()
  s.bindAddr(Port(0), "127.0.0.1")
  let p = s.getLocalAddr()[1]
  s.close()
  return int(p)

proc startMockServer(state: ptr MockState): Thread[ptr MockState] =
  let port = pickFreePort()
  # Unbuffered, and so are the clients it accepts: each recv is a single read
  # of what has arrived, which the poll before it (awaitClient) has seen. A
  # buffered recv keeps reading until it has every byte it asked for.
  state[].sock = newSocket(buffered = false)
  state[].sock.setSockOpt(OptReuseAddr, true)
  state[].sock.bindAddr(Port(port), "127.0.0.1")
  state[].sock.listen()
  state[].port = port
  state[].wakePort = port
  state[].stopping.store(false)
  state[].received.store(0)
  state[].requests = @[]
  createThread(result, mockServerThread, state)

proc stopMockServer(state: ptr MockState, th: var Thread[ptr MockState]) =
  ## Stops the worker and waits for it. Closing the listening socket is not
  ## enough to stop it: on Linux, close(2) on a socket another thread is
  ## blocked in accept(2) on does not wake that thread (macOS does wake it,
  ## with an error), so the join would wait forever. The worker instead
  ## polls the listener, and any client it is serving, every 100 ms, and
  ## once `stopping` is set it leaves without accepting or answering. One
  ## connection of our own, bounded by a 1000 ms timeout, wakes the
  ## listener's poll at once. If that wake fails, the worker still leaves
  ## through its poll: the join and the listener's close run in `finally`,
  ## and then the wake's error propagates.
  state[].stopping.store(true)
  try:
    let waker = newSocket()
    defer: waker.close()
    waker.connect("127.0.0.1", Port(state[].wakePort), timeout = 1000)
  finally:
    joinThread(th)
    state[].sock.close()

suite "appium HTTP wire protocol against mock server":

  test "newSession sends POST /session with W3C body and stores returned id":
    var state = MockState()
    var th = startMockServer(addr state)
    defer: stopMockServer(addr state, th)

    let caps = AppiumCapabilities(
      automationName: "Mac2",
      bundleId: some("com.apple.Terminal"))
    let session = newAppiumSession(
      serverUrl = "http://127.0.0.1:" & $state.port,
      caps = caps)
    check session.sessionId == "mock-sess-1"
    check state.requests.len >= 1
    let r = state.requests[0]
    check r.verb == "POST"
    check r.path == "/session"
    let parsed = parseJson(r.body)
    check parsed["capabilities"]["alwaysMatch"]["appium:automationName"].getStr ==
      "Mac2"
    check parsed["capabilities"]["alwaysMatch"]["appium:bundleId"].getStr ==
      "com.apple.Terminal"
    session.terminateSession()

  test "findElement / click / sendKeys hit the correct paths":
    var state = MockState()
    var th = startMockServer(addr state)
    defer: stopMockServer(addr state, th)

    let caps = AppiumCapabilities(automationName: "Mac2")
    let session = newAppiumSession("http://127.0.0.1:" & $state.port, caps)
    let elem = session.findElement("accessibility id", "Save")
    check elem == "elem-42"
    session.click(elem)
    session.sendKeys(elem, "hello")
    check state.requests.len >= 4
    check state.requests[1].path == "/session/mock-sess-1/element"
    let findBody = parseJson(state.requests[1].body)
    check findBody["using"].getStr == "accessibility id"
    check findBody["value"].getStr == "Save"
    check state.requests[2].path == "/session/mock-sess-1/element/elem-42/click"
    check state.requests[3].path == "/session/mock-sess-1/element/elem-42/value"
    let sendBody = parseJson(state.requests[3].body)
    check sendBody["text"].getStr == "hello"
    check sendBody["value"].len == "hello".len
    session.terminateSession()

  test "setWindowBounds invokes execute/sync with the mac2 mobile command":
    var state = MockState()
    var th = startMockServer(addr state)
    defer: stopMockServer(addr state, th)

    let caps = AppiumCapabilities(automationName: "Mac2")
    let session = newAppiumSession("http://127.0.0.1:" & $state.port, caps)
    session.setWindowBounds(100, 200, 800, 600)
    check state.requests.len >= 2
    check state.requests[1].path == "/session/mock-sess-1/execute/sync"
    let body = parseJson(state.requests[1].body)
    check body["script"].getStr == "mobile: setWindowBounds"
    let args = body["args"]
    check args.len == 1
    check args[0]["x"].getInt == 100
    check args[0]["y"].getInt == 200
    check args[0]["width"].getInt == 800
    check args[0]["height"].getInt == 600
    session.terminateSession()

  test "setWindowBounds raises on non-Mac2 automation":
    var state = MockState()
    var th = startMockServer(addr state)
    defer: stopMockServer(addr state, th)
    let caps = AppiumCapabilities(automationName: "Chromium")
    let session = newAppiumSession("http://127.0.0.1:" & $state.port, caps)
    expect AppiumError:
      session.setWindowBounds(0, 0, 100, 100)
    session.terminateSession()

# ---------------------------------------------------------------------------
# Mock server shutdown: while the worker reads a client that sent part of a
# request and stays connected, and when the wake connection fails.
# ---------------------------------------------------------------------------

proc openHalfRequest(state: ptr MockState, half: string): Socket =
  ## A real loopback client that sends `half`, an incomplete request, and
  ## stays connected. Returns once the worker has read all of `half`, so it
  ## is waiting for the rest when the test stops the server.
  result = newSocket()
  result.connect("127.0.0.1", Port(state[].port))
  result.send(half)
  for _ in 1 .. 5000:
    if state[].received.load() >= half.len:
      break
    sleep(1)

proc closedUnanswered(client: Socket): bool =
  ## True when the server has closed `client` without sending it a byte.
  ## Raises TimeoutError if the connection is still open after 1 s.
  var reply = ""
  discard client.recv(reply, 1, timeout = 1000)
  reply.len == 0

proc portIsFree(port: int): bool =
  ## True when a new loopback listener can take `port`. It sets
  ## SO_REUSEADDR as the mock's listener does, so only a listener still
  ## bound there makes the port busy, not connections it left closing.
  let probe = newSocket()
  defer: probe.close()
  probe.setSockOpt(OptReuseAddr, true)
  try:
    probe.bindAddr(Port(port), "127.0.0.1")
    probe.listen()
    result = true
  except OSError:
    result = false

proc unusedOwnedPort(): Socket =
  ## A loopback port the test owns, bound and never listening, so a
  ## connection to it fails. How it fails is the kernel's choice: Linux
  ## answers with a reset (ECONNREFUSED, an `OSError`); macOS drops the SYN
  ## to a bound socket that is not listening, so the 1000 ms connect times
  ## out (`TimeoutError`). The tests learn which with `wakeErrorAt`.
  result = newSocket()
  result.bindAddr(Port(0), "127.0.0.1")

proc wakeErrorAt(port: int): ref CatchableError =
  ## What the stop's wake connection raises on this platform when it is
  ## pointed at `port`: the same connect, with the same 1000 ms timeout, as
  ## `stopMockServer`'s. nil if it connected.
  let probe = newSocket()
  defer: probe.close()
  try:
    probe.connect("127.0.0.1", Port(port), timeout = 1000)
  except CatchableError as e:
    result = e

template checkpointStopError(stop: untyped) =
  ## `check` prints no operand values for a ref, so name the error the stop
  ## raised before the checks that judge it.
  if stop.error != nil:
    checkpoint("the stop raised " & $stop.error.name & ": " & stop.error.msg)

proc timedStop(state: ptr MockState, th: var Thread[ptr MockState]):
    tuple[error: ref CatchableError, took: Duration] =
  ## Stops the server; returns what the stop raised (nil if nothing) and how
  ## long it took. The stop must return in finite time: the worker leaves
  ## through its 100 ms poll, not when a client finishes. The tests' 10 s
  ## bound catches a stop that is slow but returns; a stop that never
  ## returns hangs the test until the harness's own time limit.
  let started = getMonoTime()
  try:
    stopMockServer(state, th)
  except CatchableError as e:
    result.error = e
  result.took = getMonoTime() - started

template checkStopReleasesHalfRequest(request: string) {.dirty.} =
  ## Stops the server while its worker reads a client that sent `request`,
  ## an incomplete one, and stays connected: the stop returns, the worker is
  ## gone, nothing is recorded and the client is closed without an answer.
  ## A template, not a proc, so that each failed check fails the test it is
  ## expanded in; dirty, so that a failure names `state` and `half`.
  let half = request
  var state = MockState()
  var th = startMockServer(addr state)
  let client = openHalfRequest(addr state, half)
  defer: client.close()
  check state.received.load() == half.len
  let stop = timedStop(addr state, th)
  checkpointStopError(stop)
  check stop.error == nil
  check stop.took < initDuration(seconds = 10)
  check not th.running
  check state.requests.len == 0 # neither the half request nor the wake
  check closedUnanswered(client)

suite "appium mock server shutdown":

  test "stop releases a worker waiting for the rest of a request's headers":
    checkStopReleasesHalfRequest("POST /session HTTP/1.1\r\n")

  test "stop releases a worker waiting for the rest of a request's body":
    checkStopReleasesHalfRequest(
      "POST /session HTTP/1.1\r\nContent-Length: 10\r\n\r\n{\"ca")

  test "a failed wake propagates after the idle worker and listener stop":
    var state = MockState()
    var th = startMockServer(addr state)
    let unused = unusedOwnedPort()
    defer: unused.close()
    state.wakePort = int(unused.getLocalAddr()[1])
    let expected = wakeErrorAt(state.wakePort)
    check expected != nil # the wake fails on this platform, as intended
    check not portIsFree(state.port) # the probe sees the open listener
    let stop = timedStop(addr state, th)
    checkpointStopError(stop)
    check stop.took < initDuration(seconds = 10)
    # The failed wake connection's own error, raised after the cleanup: the
    # same error this platform gives that connect (see `unusedOwnedPort`).
    check stop.error != nil
    check expected != nil and stop.error != nil and
      stop.error.name == expected.name
    check not th.running # the worker was joined
    check portIsFree(state.port) # the listener was closed
    check state.requests.len == 0

  test "a failed wake with half a request open releases worker and listener":
    var state = MockState()
    var th = startMockServer(addr state)
    let unused = unusedOwnedPort()
    defer: unused.close()
    state.wakePort = int(unused.getLocalAddr()[1])
    let half = "POST /session HTTP/1.1\r\n"
    let client = openHalfRequest(addr state, half)
    defer: client.close()
    check state.received.load() == half.len
    let expected = wakeErrorAt(state.wakePort)
    check expected != nil # the wake fails on this platform, as intended
    check not portIsFree(state.port) # the probe sees the open listener
    let stop = timedStop(addr state, th)
    checkpointStopError(stop)
    check stop.took < initDuration(seconds = 10)
    check stop.error != nil
    check expected != nil and stop.error != nil and
      stop.error.name == expected.name
    check not th.running
    check portIsFree(state.port)
    check state.requests.len == 0
    check closedUnanswered(client)

# ---------------------------------------------------------------------------
# Live suite — gated behind -d:appiumLive
# ---------------------------------------------------------------------------

when defined(appiumLive):
  suite "appium live (requires real Appium server)":

    test "opens a Terminal session via mac2 and terminates cleanly":
      let url =
        if getEnv("APPIUM_URL").len > 0: getEnv("APPIUM_URL")
        else: DefaultAppiumServerUrl
      let caps = AppiumCapabilities(
        automationName: "Mac2",
        bundleId: some("com.apple.Terminal"))
      let session = newAppiumSession(url, caps)
      check session.sessionId.len > 0
      session.terminateSession()
      check session.sessionId.len == 0
