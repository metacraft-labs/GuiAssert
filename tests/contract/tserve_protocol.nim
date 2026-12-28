## `guiassert serve` (spec §8): the NDJSON protocol over stdio and over an
## owner-only Unix socket, against the REAL built binary.
##
## Stand-ins: the fixture backend (spec §9.2) below the real daemon; its
## GUIASSERT_FIXTURE_DELAY_MS makes a verb slow enough to cancel, time out or
## overlap, which no real backend can be made to do on demand.

import std/[json, os, osproc, sequtils, sets, streams, strtabs, strutils, tables,
            unittest, times, monotimes]

when defined(posix):
  import std/posix

import ./harness

proc msUntil(start: MonoTime): int64 = (getMonoTime() - start).inMilliseconds

proc resultFor(d: var Daemon, id: string, events: var seq[JsonNode],
               timeoutMs = 30_000): tuple[msg: JsonNode, line: string] =
  ## Read until the result of `id`; its events are collected in order, and
  ## a message for another id is an error (callers wait for one at a time).
  while true:
    let line = d.recvRaw(timeoutMs)
    let m = parseJson(line)
    doAssert m{"id"}.getStr == id, "unexpected message while waiting for " & id & ": " & line
    case m["type"].getStr
    of "event": events.add m
    of "result": return (m, line)
    else: doAssert false, "unexpected message: " & line

proc resultFor(d: var Daemon, id: string, timeoutMs = 30_000): tuple[msg: JsonNode, line: string] =
  var ev: seq[JsonNode]
  result = d.resultFor(id, ev, timeoutMs)

proc resultsFor(d: var Daemon, ids: openArray[string],
                timeoutMs = 30_000): Table[string, JsonNode] =
  ## Read until every id in `ids` has a result. Events and results of other
  ## ids are kept out of the table; a wait longer than `timeoutMs` fails.
  let start = getMonoTime()
  while result.len < ids.len:
    let left = timeoutMs - int(msUntil(start))
    doAssert left > 0, "no result for " & ids.join(",") & " within " & $timeoutMs & " ms"
    let m = d.recv(left)
    if m["type"].getStr == "result" and m["id"].getStr in ids:
      result[m["id"].getStr] = m

proc resultsForTimed(d: var Daemon, ids: openArray[string], start: MonoTime,
                     timeoutMs = 30_000): tuple[msgs: Table[string, JsonNode],
                                                atMs: Table[string, int64]] =
  ## Like `resultsFor`, and the milliseconds from `start` at which each
  ## result arrived.
  while result.msgs.len < ids.len:
    let left = timeoutMs - int(msUntil(start))
    doAssert left > 0, "no result for " & ids.join(",") & " within " & $timeoutMs & " ms"
    let m = d.recv(left)
    if m["type"].getStr == "result" and m["id"].getStr in ids:
      result.msgs[m["id"].getStr] = m
      result.atMs[m["id"].getStr] = msUntil(start)

proc writeArgPrinter(dir: string): string =
  ## A program that writes its arguments, one per line, to `dir/args.txt`.
  ## The fixture backend records the argv a launch would receive; this
  ## program is the passthrough target the request names.
  result = dir / "print-args"
  writeFile(result, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"" & dir / "args.txt" & "\"\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
                              fpGroupExec, fpOthersRead, fpOthersExec})

proc launchArgv(st: string, pid: int): seq[string] =
  let rec = parseJson(readFile(st / "fixture" / "launches" / ($pid & ".json")))
  for a in rec["argv"]: result.add a.getStr

proc readUntilShutdown(d: var Daemon): seq[JsonNode] =
  while true:
    let m = d.recv(30_000)
    result.add m
    if m["type"].getStr == "shutdown": return

proc retryFs(op: proc () {.closure.}) =
  ## Runs a file-system step of this test with a bounded retry on the one
  ## failure that a real-time virus scanner causes on Windows: a file just
  ## written under %TEMP% is briefly held open by the scanner, so a delete or
  ## a rename of it fails with "being used by another process" (sharing
  ## violation) or "Access is denied" for a moment. The retry is for that
  ## transient error only; every other error is raised at once, and a
  ## scanner that holds the file past the bound still fails the test with the
  ## original error. The external cause is recorded in GuiAssert-pm.
  var delay = 20
  var waited = 0
  while true:
    try:
      op()
      return
    except OSError as e:
      let transient = e.errorCode == 32 or e.errorCode == 5
      if not transient or waited >= 5000:
        raise
      sleep(delay)
      waited += delay
      delay = min(delay * 2, 320)

proc restoreState(snap, st: string) =
  ## Put the state directory `st` back as `snap` holds it while a session
  ## host lives on it: every file replaced by a rename (a host reading its
  ## record never sees it missing or half-written; a record missing for a
  ## moment is a stopped session, and the host exits), and the files `snap`
  ## does not have removed. Removing `st` and copying `snap` back did both,
  ## and on a loaded machine the host saw the gap and exited.
  for f in walkDirRec(st, relative = true):
    if not fileExists(snap / f): removeFile(st / f)
  for f in walkDirRec(snap, relative = true):
    createDir((st / f).parentDir)
    let tmp = (st / f).parentDir / (".restore-" & (st / f).extractFilename)
    copyFile(snap / f, tmp)
    retryFs(proc () = moveFile(tmp, st / f))

proc maskHostPid(line: string): string =
  ## Spec §6.1: a session's host process is a new process each time it is
  ## started, so its pid is the one value of `session-start` that cannot be
  ## equal between two starts. Everything else must be byte-identical.
  var n = parseJson(line)
  if n{"data", "session", "hostPid"} != nil: n["data"]["session"]["hostPid"] = %0
  $n

suite "serve protocol":
  test "test_contract_flag_and_hello_reject_unknown_major":
    let st = freshDir("hello")
    let env = fixtureEnv(st)
    let (x1, e1, _) = cli(@["--contract", "2", "version"], env)
    check x1 == 2 and e1.errorReason == "contract-unsupported"
    let (x2, _, _) = cli(@["--contract", "1", "version"], env)
    check x2 == 0
    let (x3, e3, _) = cli(@["--contract", "one", "displays"], env)
    check x3 == 2 and e3.errorReason == "contract-unsupported"
    var d = startServe(@["serve", "--stdio"], env)
    d.send(%*{"v": 1, "id": "h2", "op": "hello", "contract": [2]})
    let (r2, _) = d.resultFor("h2")
    check r2["exit"].getInt == 2
    check r2["envelope"]["verb"].getStr == "hello"
    check r2["envelope"]["error"]["reason"].getStr == "contract-unsupported"
    check r2["envelope"]["error"]["details"]["accepted"].getBool == false
    d.send(%*{"v": 1, "id": "h1", "op": "hello", "contract": [1]})
    let (r1, _) = d.resultFor("h1")
    check r1["exit"].getInt == 0
    check r1["envelope"]["data"]["accepted"].getBool
    check r1["envelope"]["data"]["contract"]["major"].getInt == 1
    d.send(%*{"v": 1, "id": "h3", "op": "hello", "contract": [2, 1]})
    check d.resultFor("h3").msg["exit"].getInt == 0
    # A run carrying --contract 2 is refused the same way as on the CLI.
    d.send(runReq("c2", @["--contract", "2", "version"]))
    check d.resultFor("c2").msg["envelope"]["error"]["reason"].getStr == "contract-unsupported"
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0
    # A daemon asked for an unknown major refuses to start, with an envelope.
    let r = runCli(@["serve", "--stdio", "--contract", "2"], env)
    check r.exit == 2
    check envelopeOf(r).errorReason == "contract-unsupported"

  test "test_serve_ready_line_then_results_by_id":
    let st = freshDir("ready")
    var d = startServe(@["serve"], fixtureEnv(st))
    check d.ready["v"].getInt == 1
    check d.ready["type"].getStr == "ready"
    check d.ready["data"]["transport"].getStr == "stdio"
    check d.ready["data"]["pid"].getInt == d.p.processID
    check d.ready["data"]["contract"]["name"].getStr == "guiassert-desktop"
    check d.ready["data"]["guiassert"].kind == JString
    # Several requests at once: exactly one result each, matched by id.
    let ids = @["a1", "a2", "a3", "a4", "a5", "a6"]
    d.send(runReq("a1", @["version"]))
    d.send(runReq("a2", @["displays"]))
    d.send(runReq("a3", @["windows"]))
    d.send(runReq("a4", @["no-such-verb"]))
    d.send(%*{"v": 1, "id": "a5", "op": "hello", "contract": [1]})
    d.send(runReq("a6", @["--session", "nobody", "apps"]))
    var got = initCountTable[string]()
    var exits = initTable[string, int]()
    while got.len < ids.len:
      let m = d.recv()
      check m["v"].getInt == 1
      if m["type"].getStr == "result":
        got.inc m["id"].getStr
        exits[m["id"].getStr] = m["exit"].getInt
        let ev = m["envelope"]
        check m["exit"].getInt == (if ev["ok"].getBool: 0 else: ev["error"]["code"].getInt)
    for id in ids: check got[id] == 1
    check exits["a1"] == 0 and exits["a4"] == 2 and exits["a6"] == 3
    check d.reader.noLineWithin(300)       # nothing more arrives
    d.closeInput()
    let tail = d.readUntilShutdown()
    check tail[^1]["data"]["cancelled"].getInt == 0
    check d.finish() == 0

  test "the parity test's state restore keeps a live session's host":
    # The control: a gap in the record, as removing the state directory and
    # copying it back made, ends a session's host (it reads a missing record
    # as a stopped session). The same restore by renames does not.
    let st = freshDir("restore")
    let snap = freshDir("restore-snap")
    let env = fixtureEnv(st)
    check cli(@["session-start", "--kind", "headless", "--name", "s1"], env).exit == 0
    retryFs(proc () = removeDir(snap))
    retryFs(proc () = copyDir(st, snap))
    restoreState(snap, st)
    sleep(400)
    check cli(@["session-info", "s1"], env).line.contains("\"state\":\"running\"")
    removeDir(st)
    sleep(400)                       # a loaded machine's copy, slowed on purpose
    copyDir(snap, st)
    sleep(400)
    check cli(@["session-info", "s1"], env).line.contains("host-exited")
    discard cli(@["session-stop", "s1", "--force"], env)

  test "test_serve_cli_byte_parity_for_every_verb":
    let st = freshDir("parity")
    let snap = freshDir("parity-snap")
    let work = freshDir("parity-work")
    prepareWork(work)
    let env = fixtureEnv(st)
    var d = startServe(@["serve", "--stdio"], env)
    var cases = everyVerbScenario(work)
    # Failures too: the same envelope bytes whatever the transport.
    cases.insert(@["no-such-verb", "x"], 1)
    cases.insert(@["windows", "--bogus"], 1)
    cases.insert(@["session-info", "nobody"], 1)
    cases.insert(@["--capture-backend", "linux-x11", "displays"], 1)
    var n = 0
    for argv in cases:
      retryFs(proc () = removeDir(snap))
      retryFs(proc () = copyDir(st, snap))
      let r = runCli(argv, env)
      let cliLine = r.stdout.strip(leading = false, chars = {'\n'})
      restoreState(snap, st)
      inc n
      let id = "p" & $n
      d.send(runReq(id, argv))
      let (msg, line) = d.resultFor(id, 60_000)
      let served = envelopeText(line)
      check msg["exit"].getInt == r.exit
      if argv[0] == "session-start":
        check maskHostPid(served) == maskHostPid(cliLine)
      else:
        check served == cliLine
        if served != cliLine:
          checkpoint argv.join(" ") & "\n  cli:   " & cliLine & "\n  serve: " & served
          # Diagnostic (macOS liveness flake): when the two views disagree, print
          # the wall-clock time and the session record both views read, so the
          # failing CI log shows the host pid and the record state at that moment.
          let recPath = st / "sessions" / "s1.json"
          let recText = if fileExists(recPath): readFile(recPath) else: "<missing>"
          let pidAt = recText.find("\"hostPid\"")
          let pidText = if pidAt >= 0: recText[pidAt ..< min(recText.len, pidAt + 40)] else: "<no hostPid>"
          echo "DIAG parity mismatch at ", epochTime(), " ", argv.join(" "),
               " record-hostPid=", pidText
          echo "DIAG record: ", recText[0 ..< min(recText.len, 600)]
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_cancel_running_request_exits_8":
    let st = freshDir("cancel")
    var d = startServe(@["serve"], fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:20000"}))
    let start = getMonoTime()
    d.send(runReq("r1", @["displays"]))
    sleep(300)
    d.send(%*{"v": 1, "id": "c1", "op": "cancel", "target": "r1"})
    var results = initTable[string, JsonNode]()
    while results.len < 2:
      let m = d.recv()
      if m["type"].getStr == "result": results[m["id"].getStr] = m
    check msUntil(start) < 5000
    check results["c1"]["exit"].getInt == 0
    check results["c1"]["envelope"]["data"]["state"].getStr == "cancelled"
    check results["r1"]["exit"].getInt == 8
    check results["r1"]["envelope"]["error"]["reason"].getStr == "request"
    check results["r1"]["envelope"]["verb"].getStr == "displays"
    # Cancelling it again: already finished. An unknown id: exit 3.
    d.send(%*{"v": 1, "id": "c2", "op": "cancel", "target": "r1"})
    check d.resultFor("c2").msg["envelope"]["data"]["state"].getStr == "already-finished"
    d.send(%*{"v": 1, "id": "c3", "op": "cancel", "target": "never-sent"})
    let (c3, _) = d.resultFor("c3")
    check c3["exit"].getInt == 3
    check c3["envelope"]["error"]["reason"].getStr == "request"
    # A queued request (behind a running one of its session) is removed at once.
    d.send(runReq("q1", @["displays"]))
    d.send(runReq("q2", @["displays"]))
    sleep(200)
    d.send(%*{"v": 1, "id": "c4", "op": "cancel", "target": "q2"})
    var r4 = initTable[string, JsonNode]()
    while r4.len < 2:
      let m = d.recv(5000)
      if m["type"].getStr == "result": r4[m["id"].getStr] = m
    check "q2" in r4 and "c4" in r4      # q1 is still running
    check r4["q2"]["exit"].getInt == 8
    d.send(%*{"v": 1, "id": "c5", "op": "cancel", "target": "q1"})
    var r5 = initTable[string, JsonNode]()
    while r5.len < 2:
      let m = d.recv(5000)
      if m["type"].getStr == "result": r5[m["id"].getStr] = m
    check r5["q1"]["exit"].getInt == 8
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_timeout_exits_7":
    let st = freshDir("timeout")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:20000"})
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(%*{"v": 1, "id": "t1", "op": "run", "argv": ["displays"], "timeoutMs": 300})
    let (m, _) = d.resultFor("t1")
    check msUntil(start) < 5000
    check m["exit"].getInt == 7
    check m["envelope"]["error"]["reason"].getStr == "deadline"
    # timeoutMs and --timeout-ms in the argv are one flag given twice.
    d.send(%*{"v": 1, "id": "t2", "op": "run", "argv": ["--timeout-ms", "100", "displays"],
              "timeoutMs": 300})
    check d.resultFor("t2").msg["exit"].getInt == 2
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0
    # The same deadline on the one-shot CLI.
    let (cx, ce, _) = cli(@["--timeout-ms", "300", "displays"], env)
    check cx == 7 and ce.errorReason == "deadline"

  test "test_serve_passthrough_timeout_ms_leaves_program_argv":
    # timeoutMs is the request's limit, carried beside argv. A passthrough
    # program receives exactly the arguments the client sent, including a
    # `--timeout-ms` that belongs to the program.
    let st = freshDir("pass-argv")
    let work = freshDir("pass-argv-work")
    let env = fixtureEnv(st)
    let printer = writeArgPrinter(work)
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(%*{"v": 1, "id": "p1", "op": "run",
              "argv": ["app-launch", "--", printer, "hello", "--timeout-ms", "999"],
              "timeoutMs": 8000})
    let (m, line) = d.resultFor("p1", 15_000)
    check msUntil(start) < 10_000
    if m["exit"].getInt != 0: checkpoint "passthrough launch answered: " & line
    check m["exit"].getInt == 0
    let pid = m["envelope"]["data"]["app"]["pid"].getInt
    check launchArgv(st, pid) == @[printer, "hello", "--timeout-ms", "999"]
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_passthrough_request_times_out":
    # A passthrough request whose work exceeds timeoutMs answers exit 7 /
    # deadline. The limit is not handed to the launched program.
    let st = freshDir("pass-to")
    let work = freshDir("pass-to-work")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "app-launch:20000"})
    let printer = writeArgPrinter(work)
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(%*{"v": 1, "id": "p2", "op": "run",
              "argv": ["app-launch", "--", printer, "slow"],
              "timeoutMs": 800})
    let (m, _) = d.resultFor("p2", 15_000)
    check msUntil(start) < 8000
    check m["exit"].getInt == 7
    check m["envelope"]["error"]["reason"].getStr == "deadline"
    check m["envelope"]["verb"].getStr == "app-launch"
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_queued_timeout_ms_expires_without_starting":
    # A queued request whose timeoutMs runs out is answered then, with the
    # same timeout as a running one, exactly once, and never starts.
    # Requests behind it in its session go on.
    let st = freshDir("q-to")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:6000"})
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(runReq("slow", @["displays"]))
    d.send(%*{"v": 1, "id": "queued", "op": "run", "argv": ["windows"],
              "timeoutMs": 1200})
    d.send(runReq("after", @["windows"]))
    let got = d.resultsForTimed(["slow", "queued", "after"], start, 20_000)
    check got.msgs["queued"]["exit"].getInt == 7
    check got.msgs["queued"]["envelope"]["ok"].getBool == false
    if not got.msgs["queued"]["envelope"]["ok"].getBool:
      check got.msgs["queued"]["envelope"]["error"]["reason"].getStr == "deadline"
    check got.msgs["queued"]["envelope"]["verb"].getStr == "windows"
    check got.atMs["queued"] < 5000
    check got.atMs["queued"] < got.atMs["slow"]
    check got.msgs["slow"]["exit"].getInt == 0
    check got.msgs["after"]["exit"].getInt == 0
    check msUntil(start) < 18_000
    # The queued request answered once: a later cancel names it finished.
    d.send(%*{"v": 1, "id": "cq", "op": "cancel", "target": "queued"})
    check d.resultFor("cq", 5000).msg["envelope"]["data"]["state"].getStr ==
      "already-finished"
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_timeout_ms_remainder_after_queue_wait":
    # A request that starts after waiting has only the rest of its time.
    let st = freshDir("remain")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:2500,windows:2500"})
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(runReq("first", @["displays"]))
    d.send(%*{"v": 1, "id": "second", "op": "run", "argv": ["windows"],
              "timeoutMs": 3500})
    let got = d.resultsFor(["first", "second"], 20_000)
    check got["first"]["exit"].getInt == 0
    check got["second"]["exit"].getInt == 7
    check got["second"]["envelope"]["ok"].getBool == false
    if not got["second"]["envelope"]["ok"].getBool:
      check got["second"]["envelope"]["error"]["reason"].getStr == "deadline"
    check msUntil(start) < 12_000
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_cancel_queued_request_with_timeout_ms":
    let st = freshDir("q-cancel")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:8000"})
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(runReq("slow", @["displays"]))
    d.send(%*{"v": 1, "id": "queued", "op": "run", "argv": ["windows"],
              "timeoutMs": 20_000})
    sleep(300)
    d.send(%*{"v": 1, "id": "c1", "op": "cancel", "target": "queued"})
    let got = d.resultsFor(["queued", "c1"], 10_000)
    check msUntil(start) < 5000
    check got["c1"]["exit"].getInt == 0
    check got["c1"]["envelope"]["data"]["state"].getStr == "cancelled"
    check got["queued"]["exit"].getInt == 8
    check got["queued"]["envelope"]["error"]["reason"].getStr == "request"
    d.send(%*{"v": 1, "id": "c2", "op": "cancel", "target": "slow"})
    discard d.resultsFor(["slow", "c2"], 10_000)
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_request_without_timeout_ms":
    let st = freshDir("no-to")
    let env = fixtureEnv(st)
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(runReq("n1", @["displays"]))
    let (m, _) = d.resultFor("n1", 10_000)
    check msUntil(start) < 8000
    check m["exit"].getInt == 0
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0
    # The daemon's own --timeout-ms still applies when the request has none.
    # The work lasts longer than the default, so ignoring the default would
    # let the request finish with exit 0.
    let envSlow = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:2500"})
    var d2 = startServe(@["serve", "--timeout-ms", "800"], envSlow)
    let start2 = getMonoTime()
    d2.send(runReq("n2", @["displays"]))
    let m2 = d2.resultFor("n2", 8_000).msg
    check msUntil(start2) < 5000
    check m2["exit"].getInt == 7
    check m2["envelope"]["error"]["reason"].getStr == "deadline"
    d2.closeInput()
    discard d2.readUntilShutdown()
    check d2.finish() == 0

  test "test_serve_timeout_ms_above_cli_limit_is_refused":
    # timeoutMs uses the same 1..86400000 range as --timeout-ms. A value
    # that overflows the deadline clock is exit 2, and the daemon stays up.
    let st = freshDir("to-hi")
    let env = fixtureEnv(st)
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(%*{"v": 1, "id": "big", "op": "run", "argv": ["version"],
              "timeoutMs": 10_000_000_000_000'i64})
    let (big, _) = d.resultFor("big", 5_000)
    check msUntil(start) < 4000
    check big["exit"].getInt == 2
    check big["envelope"]["ok"].getBool == false
    if not big["envelope"]["ok"].getBool:
      check big["envelope"]["error"]["reason"].getStr == "invalid-value"
    d.send(%*{"v": 1, "id": "hi", "op": "run", "argv": ["displays"],
              "timeoutMs": 86_400_001})
    let (hi, _) = d.resultFor("hi", 5_000)
    check hi["exit"].getInt == 2
    # Other integers a request can carry stay inside JSON's 53-bit range
    # and do not take the daemon down.
    d.send("{\"v\":1,\"id\":\"hv\",\"op\":\"hello\",\"contract\":[10000000000000]}")
    check d.resultFor("hv", 5_000).msg["exit"].getInt == 2
    d.send(runReq("alive", @["version"]))
    check d.resultFor("alive", 5_000).msg["exit"].getInt == 0
    check msUntil(start) < 12_000
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_timeout_ms_conflict_while_queued":
    # timeoutMs plus --timeout-ms in argv is conflicting-arguments even
    # when the request waits behind another of its session. The conflict
    # is decided on arrival, so the queue wait cannot turn it into a
    # deadline.
    let st = freshDir("q-dup")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:4000"})
    var d = startServe(@["serve"], env)
    let start = getMonoTime()
    d.send(runReq("slow", @["displays"]))
    d.send(%*{"v": 1, "id": "dup", "op": "run",
              "argv": ["--timeout-ms", "100", "windows"], "timeoutMs": 800})
    let got = d.resultsForTimed(["slow", "dup"], start, 12_000)
    check got.msgs["dup"]["exit"].getInt == 2
    check got.msgs["dup"]["envelope"]["error"]["reason"].getStr ==
      "conflicting-arguments"
    check got.atMs["dup"] < 2500
    check got.msgs["slow"]["exit"].getInt == 0
    check msUntil(start) < 10_000
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_queued_timeout_expires_during_request_stream":
    # A queued timeoutMs is answered when it runs out even if the main
    # thread is still handling a long burst of later requests.
    let st = freshDir("q-stream")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:20000"})
    var d = startServe(@["serve"], env)
    const burst = 200_000
    d.send(runReq("slow", @["displays"]))
    d.send(%*{"v": 1, "id": "queued", "op": "run", "argv": ["windows"],
              "timeoutMs": 400})
    var blob = newStringOfCap(burst * 56)
    for i in 0 ..< burst:
      blob.add "{\"v\":1,\"id\":\"h" & $i & "\",\"op\":\"hello\",\"contract\":[1]}\n"
    d.p.inputStream.write(blob)
    d.p.inputStream.flush()
    # Leave stdout unread past the queued limit so a daemon that expires
    # only when idle cannot answer until this burst has been drained.
    sleep(2000)
    let start = getMonoTime()
    var queued: JsonNode
    var hellos = 0
    var hellosWhenQueued = -1
    var sawSlow = false
    while queued.isNil or hellos < burst:
      let left = 90_000 - int(msUntil(start))
      doAssert left > 0, "queued timeout or hello burst did not finish in time"
      let line = d.recvRaw(left)
      if "\"type\":\"result\"" notin line: continue
      if "\"id\":\"queued\"" in line:
        queued = parseJson(line)
        hellosWhenQueued = hellos
      elif "\"id\":\"h" in line:
        inc hellos
      elif "\"id\":\"slow\"" in line:
        sawSlow = true
    check queued["exit"].getInt == 7
    check queued["envelope"]["error"]["reason"].getStr == "deadline"
    # The burst is still in flight when the queued limit is answered.
    check hellosWhenQueued >= 0 and hellosWhenQueued < burst
    check hellos == burst
    check msUntil(start) < 90_000
    if not sawSlow:
      d.send(%*{"v": 1, "id": "cs", "op": "cancel", "target": "slow"})
      discard d.resultsFor(["slow", "cs"], 10_000)
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  when defined(posix):
    test "test_serve_timeout_ms_counts_from_arrival_while_main_busy":
      # The reader stamps arrival. A request that waits while the main
      # thread stops a closed connection's owner session still uses that
      # arrival time, so a short timeoutMs expires instead of starting
      # afterwards with a fresh limit.
      let st = freshDir("arr-busy")
      setFilePermissions(st, {fpUserRead, fpUserWrite, fpUserExec})
      let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "session-stop:3000"})
      var d = startServe(@["serve", "--listen", "unix:"], env)
      let path = st / "serve.sock"
      proc connectTo(p: string): cint =
        result = cint(socket(AF_UNIX, SOCK_STREAM, 0))
        var sa: Sockaddr_un
        sa.sun_family = TSa_Family(AF_UNIX)
        for i, ch in p: sa.sun_path[i] = ch
        doAssert connect(SocketHandle(result), cast[ptr SockAddr](addr sa),
                         SockLen(sizeof(sa))) == 0, "connect failed"
      proc sendLine(fd: cint, s: string) =
        let data = s & "\n"
        doAssert posix.write(fd, unsafeAddr data[0], data.len) == data.len
      let c1 = connectTo(path)
      var r1 = initSocketReader(c1)
      check parseJson(r1.readLine(10_000))["type"].getStr == "ready"
      sendLine(c1, $runReq("own", @["session-start", "--kind", "headless",
                                    "--name", "busyown", "--lifetime", "owner"]))
      check parseJson(r1.readLine(10_000))["exit"].getInt == 0
      let c2 = connectTo(path)
      var r2 = initSocketReader(c2)
      check parseJson(r2.readLine(10_000))["type"].getStr == "ready"
      let start = getMonoTime()
      discard posix.close(c1)
      sleep(400)
      sendLine(c2, $(%*{"v": 1, "id": "fast", "op": "run", "argv": ["version"],
                        "timeoutMs": 600}))
      let fast = parseJson(r2.readLine(8_000))
      check msUntil(start) < 7000
      check fast["id"].getStr == "fast"
      check fast["exit"].getInt == 7
      if fast["exit"].getInt != 0:
        check fast["envelope"]["error"]["reason"].getStr == "deadline"
      sendLine(c2, $(%*{"v": 1, "id": "alive", "op": "run", "argv": ["version"]}))
      check parseJson(r2.readLine(5_000))["exit"].getInt == 0
      sendLine(c2, $(%*{"v": 1, "id": "bye", "op": "shutdown"}))
      check parseJson(r2.readLine(5_000))["id"].getStr == "bye"
      check parseJson(r2.readLine(5_000))["type"].getStr == "shutdown"
      discard posix.close(c2)
      check d.finish() == 0

  test "test_serve_timeout_ms_and_argv_timeout_ms_conflict":
    # timeoutMs and --timeout-ms in the argv are the same limit given twice.
    # A --timeout-ms after `--` belongs to the program and is not that flag.
    let st = freshDir("to-dup")
    let work = freshDir("to-dup-work")
    let env = fixtureEnv(st)
    let printer = writeArgPrinter(work)
    var d = startServe(@["serve"], env)
    d.send(%*{"v": 1, "id": "t2", "op": "run",
              "argv": ["--timeout-ms", "100", "displays"], "timeoutMs": 300})
    let (dup, _) = d.resultFor("t2", 10_000)
    check dup["exit"].getInt == 2
    check dup["envelope"]["error"]["reason"].getStr == "conflicting-arguments"
    d.send(%*{"v": 1, "id": "t3", "op": "run",
              "argv": ["app-launch", "--", printer, "--timeout-ms", "100"],
              "timeoutMs": 8000})
    let (okLaunch, line) = d.resultFor("t3", 15_000)
    if okLaunch["exit"].getInt != 0: checkpoint "passthrough with program --timeout-ms: " & line
    check okLaunch["exit"].getInt == 0
    let pid = okLaunch["envelope"]["data"]["app"]["pid"].getInt
    check launchArgv(st, pid) == @[printer, "--timeout-ms", "100"]
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_duplicate_inflight_id_is_protocol_error":
    let st = freshDir("dup")
    var d = startServe(@["serve"], fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:20000"}))
    d.send(runReq("r1", @["displays"]))
    sleep(200)
    d.send(runReq("r1", @["type", "SHOULD-NOT-RUN"]))
    let pe = d.recv(5000)
    check pe["type"].getStr == "protocol-error"
    check pe["error"]["code"].getInt == 2
    check pe["error"]["kind"].getStr == "bad-args"
    check "r1" in pe["error"]["message"].getStr
    # Malformed lines and unknown keys: protocol-errors, the connection stays.
    for bad in ["not json", "[1, 2]", "{\"v\":1,\"op\":\"run\",\"argv\":[\"version\"]}",
                "{\"v\":1,\"id\":\"k\",\"op\":\"run\",\"argv\":[\"version\"],\"extra\":1}",
                "{\"v\":1,\"id\":\"k\",\"op\":\"teleport\"}",
                "{\"v\":2,\"id\":\"k\",\"op\":\"hello\",\"contract\":[1]}",
                "{\"v\":1,\"id\":\"bad id\",\"op\":\"hello\",\"contract\":[1]}",
                "{\"v\":1,\"id\":\"k\",\"op\":\"run\",\"argv\":[1]}",
                "x".repeat(1_100_000)]:
      d.send(bad)
      let m = d.recv(10_000)
      check m["type"].getStr == "protocol-error"
      check m["error"]["code"].getInt == 2
    d.send(%*{"v": 1, "id": "alive", "op": "hello", "contract": [1]})
    check d.resultFor("alive").msg["exit"].getInt == 0
    d.send(%*{"v": 1, "id": "c", "op": "cancel", "target": "r1"})
    var n = 0
    while n < 2:
      if d.recv()["type"].getStr == "result": inc n
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0
    # The duplicate never ran: the field holds no typed text.
    let (vx, ve, _) = cli(@["element", "/app[4242]/window[0]/text-field[0]"], fixtureEnv(st))
    check vx == 0
    check ve.data["element"]["value"].getStr == ""

  test "test_serve_same_session_requests_run_in_order":
    let st = freshDir("order")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:1500"})
    for s in ["sa", "sb"]:
      check cli(@["session-start", "--kind", "headless", "--name", s], env).exit == 0
    var d = startServe(@["serve"], env)
    # A slow `type` then a fast BackSpace on one session: in arrival order.
    d.send(runReq("t1", @["type", "abc", "--interval-ms", "150"]))
    d.send(runReq("t2", @["key", "BackSpace"]))
    var order: seq[string]
    while order.len < 2:
      let m = d.recv()
      if m["type"].getStr == "result":
        check m["exit"].getInt == 0
        order.add m["id"].getStr
    check order == @["t1", "t2"]
    d.send(runReq("v", @["element", "/app[4242]/window[0]/text-field[0]"]))
    check d.resultFor("v").msg["envelope"]["data"]["element"]["value"].getStr == "ab"
    # Different sessions overlap ...
    var start = getMonoTime()
    d.send(runReq("d1", @["--session", "sa", "displays"]))
    d.send(runReq("d2", @["--session", "sb", "displays"]))
    var n = 0
    while n < 2:
      if d.recv()["type"].getStr == "result": inc n
    let parallel = msUntil(start)
    # ... and the same session does not (the control).
    start = getMonoTime()
    d.send(runReq("d3", @["--session", "sa", "displays"]))
    d.send(runReq("d4", @["--session", "sa", "displays"]))
    n = 0
    while n < 2:
      if d.recv()["type"].getStr == "result": inc n
    let serial = msUntil(start)
    check serial >= 1200
    # Overlapped, the two 1500 ms verbs end about one delay sooner than the
    # same pair in series. The delay is long enough that a 400 ms margin is
    # well below the saving: at 600 ms a loaded machine's start-up noise
    # (measured 1449 vs 1371 ms on macOS, 2026-11-22) could consume the margin.
    # Compared with the series measured here, on the same machine at the same
    # moment, not with a fixed number.
    check parallel + 400 < serial
    checkpoint "parallel " & $parallel & " ms, serial " & $serial & " ms"
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0
    for s in ["sa", "sb"]:
      check cli(@["session-stop", s], env).exit == 0

  test "test_serve_events_seq_has_no_gaps":
    let st = freshDir("events")
    let work = freshDir("events-work")
    var d = startServe(@["serve"], fixtureEnv(st))
    var ev: seq[JsonNode]
    d.send(runReq("rec", @["record", "--out", work / "r", "--duration-ms", "300", "--fps", "10"]))
    let (rm, _) = d.resultFor("rec", ev)
    check rm["exit"].getInt == 0
    # Without the media backend the recording is a PNG sequence, and says so.
    let recd = rm["envelope"]["data"]["recording"]
    if isMinimalBinary():
      check recd["format"].getStr == "png-sequence"
      check toSeq(walkFiles(work / "r" / "*.png")).len == 3
    else:
      check recd["format"].getStr == "mp4"
      check fileExists(work / "r")
    check recd["frames"].getInt == 3 and recd["durationMs"].getInt == 300
    check ev.len == 3
    for i, e in ev:
      check e["seq"].getInt == i
      check e["event"].getStr == "progress"
      check e["data"]["frames"].getInt == i + 1
      check e["data"]["elapsedMs"].getInt == (i + 1) * 100
    var pv: seq[JsonNode]
    d.send(runReq("w", @["wait", "--element", "--role", "dialog", "--wait-ms", "200",
                         "--interval-ms", "50"]))
    let (wm, _) = d.resultFor("w", pv)
    check wm["exit"].getInt == 7
    check wm["envelope"]["error"]["details"]["attempts"].getInt == pv.len
    check pv.len == 5
    for i, e in pv:
      check e["seq"].getInt == i
      check e["event"].getStr == "poll"
      check e["data"]["attempt"].getInt == i + 1
      check e["data"]["elapsedMs"].getInt == i * 50
      check e["data"]["observed"].getInt == 0
    # watch streams windows-changed events, numbered the same way.
    var wv: seq[JsonNode]
    d.send(runReq("wa", @["watch", "--windows", "--duration-ms", "250"]))
    let (wam, _) = d.resultFor("wa", wv)
    check wam["exit"].getInt == 0
    check wv.len >= 1 and wv[0]["event"].getStr == "windows-changed"
    check wam["envelope"]["data"]["events"].getInt == wv.len
    for i, e in wv: check e["seq"].getInt == i
    d.closeInput()
    discard d.readUntilShutdown()
    check d.finish() == 0

  test "test_serve_shutdown_on_stdin_eof_stops_owner_sessions":
    let st = freshDir("eof")
    let env = fixtureEnv(st, {"GUIASSERT_FIXTURE_DELAY_MS": "displays:20000"})
    var d = startServe(@["serve"], env)
    d.send(runReq("o", @["session-start", "--kind", "headless", "--name", "own",
                         "--lifetime", "owner"]))
    let (om, _) = d.resultFor("o")
    check om["exit"].getInt == 0
    let ownPid = om["envelope"]["data"]["session"]["hostPid"].getInt
    d.send(runReq("k", @["session-start", "--kind", "headless", "--name", "kept"]))
    check d.resultFor("k").msg["exit"].getInt == 0
    d.send(runReq("slow", @["displays"]))
    sleep(200)
    d.closeInput()
    let msgs = d.readUntilShutdown()
    check d.finish() == 0
    var slowResult: JsonNode
    for m in msgs:
      if m["type"].getStr == "result" and m["id"].getStr == "slow": slowResult = m
    check slowResult != nil
    check slowResult["exit"].getInt == 8
    check slowResult["envelope"]["error"]["reason"].getStr == "shutdown"
    let sd = msgs[^1]
    check sd["type"].getStr == "shutdown" and sd["v"].getInt == 1
    check sd["data"]["cancelled"].getInt == 1
    check sd["data"]["sessionsStopped"].getInt == 1
    # The owner session is gone, its host too; the detached one is running.
    let (ix, ie, _) = cli(@["session-info", "own"], env)
    check ix == 3 and ie.errorReason == "session"
    when defined(posix):
      check posix.kill(Pid(ownPid), 0) != 0
    let (kx, ke, _) = cli(@["session-info", "kept"], env)
    check kx == 0 and ke.data["session"]["state"].getStr == "running"
    check cli(@["session-stop", "kept"], env).exit == 0

  test "test_serve_session_state_events_for_owner_sessions":
    # Spec §8.4: `session-state` is a connection event (id null, its own seq)
    # for the connection's owner sessions only.
    let st = freshDir("sstate")
    let env = fixtureEnv(st)
    var d = startServe(@["serve"], env)
    var hostPids = initTable[string, int]()
    for (id, name, lifetime) in [("a", "own-a", "owner"), ("b", "own-b", "owner"),
                                 ("c", "kept-c", "detached")]:
      d.send(runReq(id, @["session-start", "--kind", "headless", "--name", name,
                          "--lifetime", lifetime]))
      let (m, line) = d.resultFor(id)
      # A failure names its error here, so it is never a bare exit code.
      if m["exit"].getInt != 0: checkpoint "session-start " & name & " answered: " & line
      check m["exit"].getInt == 0
      hostPids[name] = m["envelope"]["data"]["session"]["hostPid"].getInt
    # Nothing is sent while nothing changes.
    check d.reader.noLineWithin(700)
    # The host of an owner session and of a detached one die.
    for name in ["own-b", "kept-c"]:
      when defined(posix):
        check posix.kill(Pid(hostPids[name]), SIGKILL) == 0
      else:
        discard execCmd("taskkill /F /PID " & $hostPids[name])
    let ev = d.recv(5000)
    check ev["type"].getStr == "event"
    check ev["id"].kind == JNull
    check ev["seq"].getInt == 0
    check ev["event"].getStr == "session-state"
    check ev["data"]["session"]["id"].getStr == "own-b"
    check ev["data"]["session"]["state"].getStr == "error"
    check ev["data"]["session"]["stateReason"].getStr == "host-exited"
    # Negative control: the detached session's death is not this
    # connection's event, and the dead owner session is reported once.
    check d.reader.noLineWithin(1200)
    # A request still gets its own events numbered from 0.
    var pv: seq[JsonNode]
    d.send(runReq("w", @["wait", "--element", "--role", "dialog", "--wait-ms", "100",
                         "--interval-ms", "50"]))
    discard d.resultFor("w", pv)
    check pv.len == 3 and pv[0]["seq"].getInt == 0
    # Shutdown stops both owner sessions: one event each, before the
    # shutdown line, continuing the connection's seq.
    d.closeInput()
    let msgs = d.readUntilShutdown()
    check d.finish() == 0
    check msgs.len == 3
    var stopped: seq[string]
    for i, m in msgs[0 ..< ^1]:
      check m["id"].kind == JNull and m["event"].getStr == "session-state"
      check m["seq"].getInt == i + 1
      check m["data"]["session"]["state"].getStr == "stopped"
      stopped.add m["data"]["session"]["id"].getStr
    check toHashSet(stopped) == toHashSet(["own-a", "own-b"])
    check msgs[^1]["data"]["sessionsStopped"].getInt == 2
    check cli(@["session-stop", "kept-c"], env).exit == 0

  when defined(posix):
    test "test_serve_socket_is_owner_only":
      let st = freshDir("sock")
      let env = fixtureEnv(st)
      var d = startServe(@["serve", "--listen", "unix:"], env)
      let path = st / "serve.sock"
      check d.ready["data"]["transport"].getStr == "unix"
      check d.ready["data"]["path"].getStr == path
      var sst: Stat
      check lstat(path.cstring, sst) == 0
      check S_ISSOCK(sst.st_mode)
      check (int(sst.st_mode) and 0o777) == 0o600
      var dst: Stat
      check stat(st.cstring, dst) == 0
      check (int(dst.st_mode) and 0o777) == 0o700
      proc connectTo(p: string): cint =
        result = cint(socket(AF_UNIX, SOCK_STREAM, 0))
        var sa: Sockaddr_un
        sa.sun_family = TSa_Family(AF_UNIX)
        for i, ch in p: sa.sun_path[i] = ch
        doAssert connect(SocketHandle(result), cast[ptr SockAddr](addr sa),
                         SockLen(sizeof(sa))) == 0, "connect failed"
      proc sendLine(fd: cint, s: string) =
        let data = s & "\n"
        doAssert posix.write(fd, unsafeAddr data[0], data.len) == data.len
      let c1 = connectTo(path)
      var r1 = initSocketReader(c1)
      let ready = parseJson(r1.readLine(10_000))
      check ready["type"].getStr == "ready"
      # The same protocol as stdio, the same bytes as the CLI.
      let (_, _, cliLine) = cli(@["displays"], env)
      sendLine(c1, $runReq("s1", @["displays"]))
      let line = r1.readLine(10_000)
      check envelopeText(line) == cliLine
      sendLine(c1, "garbage")
      check parseJson(r1.readLine(10_000))["type"].getStr == "protocol-error"
      sendLine(c1, $runReq("own", @["session-start", "--kind", "headless", "--name", "sockown",
                                    "--lifetime", "owner"]))
      let own = parseJson(r1.readLine(10_000))
      check own["exit"].getInt == 0
      # A second, independent connection.
      let c2 = connectTo(path)
      var r2 = initSocketReader(c2)
      check parseJson(r2.readLine(10_000))["type"].getStr == "ready"
      sendLine(c2, $runReq("s1", @["version"]))         # the same id: another connection
      check parseJson(r2.readLine(10_000))["exit"].getInt == 0
      # Closing connection 1 stops its owner session, not the daemon.
      discard posix.close(c1)
      var gone = false
      for i in 0 ..< 50:
        if cli(@["session-info", "sockown"], env).exit == 3:
          gone = true
          break
        sleep(100)
      check gone
      sendLine(c2, $(%*{"v": 1, "id": "bye", "op": "shutdown"}))
      check parseJson(r2.readLine(10_000))["id"].getStr == "bye"
      check parseJson(r2.readLine(10_000))["type"].getStr == "shutdown"
      discard posix.close(c2)
      check d.finish() == 0
      check not fileExists(path)
      # A socket directory others can enter is refused.
      let openDir = freshDir("sock-open")
      setFilePermissions(openDir, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
                                fpGroupExec, fpOthersRead, fpOthersExec})
      let r = runCli(@["serve", "--listen", "unix:" & openDir / "s.sock"], env)
      check r.exit == 2
      check envelopeOf(r).errorReason == "invalid-value"
      check not fileExists(openDir / "s.sock")

cleanupFreshDirs()
