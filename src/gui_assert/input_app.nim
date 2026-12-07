## GuiAssert keyboard input on macOS, posted to ONE PROCESS by a signed bundle
## that holds the grant.
##
## ## Why a bundle, and why by pid
##
## `input.nim` types through `osascript` → System Events, which delivers to the
## FRONTMOST application and runs in the caller's own process. That has two
## consequences, and each one matters for a test:
##
##   * the Accessibility grant must belong to whatever is *responsible* for the
##     caller (a terminal, `sshd`, an agent's shell), which hands every process
##     that terminal ever runs the right to type into any window;
##   * a window that cannot be brought to the front by name cannot be typed
##     into reliably. A bare executable with no bundle (no scripting
##     dictionary) is exactly such a window.
##
## This module is the input counterpart of `screen_capture.nim`'s
## `GuiAssertCapture.app`, and follows it point by point:
##
##   * a dedicated bundle, `GuiAssertInput.app`
##     (`com.metacraft-labs.guiassert.input`), signed with the same identity
##     (`screen_capture.detectSigningIdentity`, so the grant survives rebuilds
##     exactly when the capture grant does), launched with `open -n -g -W -a`
##     so launchd is its parent and the bundle is its own responsible process;
##   * a Swift helper (`helpers/input_post.swift`) that answers through a
##     `--report` file, the only channel `open` leaves;
##   * events posted with `CGEventPostToPid` to the target process, so no
##     focus change is needed and nothing else receives them;
##   * a preflight on every call: `CGPreflightPostEventAccess` and
##     `AXIsProcessTrusted`, both recorded in the report. A posted CGEvent that
##     the system drops for lack of a grant returns nothing, so a call made
##     without the grant is refused as `denied` rather than reported as typed.
##
## Which grant `CGEventPostToPid` needs on a given macOS (PostEvent alone, or
## full Accessibility) is a measurement, not an assumption; the report carries
## both answers so the record says which one the host had.
##
## The pure parts — key-event construction, the wire format, the helper's
## argv, the report parser and the bundle's `Info.plist` — are unit-tested on
## any host (`tests/tinput_app.nim`). Everything that runs the bundle is
## macOS-only and refuses elsewhere.

import std/[os, osproc, strutils, streams, tempfiles, times]
import ./input          # KeyModifier, keyCodeFor
import ./swift_helper   # compileSwiftHelper, resolveSwiftc, SwiftHelperError
import ./screen_capture # detectSigningIdentity, designatedRequirement, satisfiesRequirement

type
  InputStatus* = enum
    ## The helper's `status=` value. "The target is gone", "I may not post"
    ## and "I posted" are never reported alike.
    isOk              ## every event was posted
    isUsage           ## the helper was invoked wrongly (a GuiAssert bug)
    isTargetNotFound  ## no live process with that pid
    isDenied          ## neither PostEvent nor Accessibility is granted
    isPostFailed      ## an event could not be created or posted
    isUnknown         ## unparseable report

  KeyEvent* = object
    ## One key press (down then up) for the helper. `keyCode` is a macOS
    ## virtual key code; `flags` is a `CGEventFlags` mask; `text`, when not
    ## empty, is set on both events with `CGEventKeyboardSetUnicodeString`.
    keyCode*: int
    flags*: uint64
    text*: string

  InputReport* = object
    ## Everything the helper attested about one invocation.
    status*: InputStatus
    code*: int
    mode*: string
    pid*: int
    targetAlive*: bool
    targetName*: string
    postEventAccess*: bool   ## CGPreflightPostEventAccess()
    axTrusted*: bool         ## AXIsProcessTrusted()
    eventsRequested*: int
    eventsPosted*: int
    message*: string
    raw*: string

  InputAppUnavailable* = object of CatchableError
    ## The host cannot run the input bundle at all (not macOS, no `swiftc`).
    ## Not fixable by granting anything.

  InputAppError* = object of CatchableError
    ## A post that was attempted and failed.
    report*: InputReport

  InputAppDenied* = object of InputAppError
    ## The bundle holds neither grant. Fixable at the console; see
    ## `inputGrantInstructions`.

  InputTargetNotFound* = object of InputAppError
    ## No live process has the pid.

const
  defaultInputBundleId* = "com.metacraft-labs.guiassert.input"
  defaultInputAppName* = "GuiAssertInput.app"
  inputHelperCacheName* = "gui_assert_input_post_helper"
  inputHelperBinName* = "input_post"
  inputAppExecutable* = "guiassert-input"

  # CGEventFlags (CGEventTypes.h).
  cgFlagShift* = 0x0002_0000'u64
  cgFlagControl* = 0x0004_0000'u64
  cgFlagAlternate* = 0x0008_0000'u64
  cgFlagCommand* = 0x0010_0000'u64

# ---------------------------------------------------------------------------
# Pure: key events
# ---------------------------------------------------------------------------

proc cgFlags*(modifiers: set[KeyModifier]): uint64 =
  ## The `CGEventFlags` mask for a modifier set.
  for m in modifiers:
    case m
    of modCommand: result = result or cgFlagCommand
    of modOption: result = result or cgFlagAlternate
    of modControl: result = result or cgFlagControl
    of modShift: result = result or cgFlagShift

const usAnsiKeyCodes = [
  # The ANSI US layout's virtual key codes for printable ASCII, unshifted and
  # shifted. A key event carries its character too (`text`), so a layout other
  # than US still receives the right character; the key code is what a
  # front-end's key-binding table matches on.
  ('a', 0), ('s', 1), ('d', 2), ('f', 3), ('h', 4), ('g', 5), ('z', 6),
  ('x', 7), ('c', 8), ('v', 9), ('b', 11), ('q', 12), ('w', 13), ('e', 14),
  ('r', 15), ('y', 16), ('t', 17), ('1', 18), ('2', 19), ('3', 20),
  ('4', 21), ('6', 22), ('5', 23), ('=', 24), ('9', 25), ('7', 26),
  ('-', 27), ('8', 28), ('0', 29), (']', 30), ('o', 31), ('u', 32),
  ('[', 33), ('i', 34), ('p', 35), ('l', 37), ('j', 38), ('\'', 39),
  ('k', 40), (';', 41), ('\\', 42), (',', 43), ('/', 44), ('n', 45),
  ('m', 46), ('.', 47), ('`', 50), (' ', 49),
]

const usShifted = [
  # Shifted character -> its unshifted key.
  ('!', '1'), ('@', '2'), ('#', '3'), ('$', '4'), ('%', '5'), ('^', '6'),
  ('&', '7'), ('*', '8'), ('(', '9'), (')', '0'), ('_', '-'), ('+', '='),
  ('{', '['), ('}', ']'), ('|', '\\'), (':', ';'), ('"', '\''), ('<', ','),
  ('>', '.'), ('?', '/'), ('~', '`'),
]

proc usKeyCode(c: char): int =
  for (k, code) in usAnsiKeyCodes:
    if k == c: return code
  -1

proc charEvent*(c: char; modifiers: set[KeyModifier] = {}): KeyEvent =
  ## The event for one printable ASCII character: its US key code, Shift added
  ## for an upper-case letter or a shifted symbol, and the character itself.
  ## Raises `InputError` for a character with no key on the US layout.
  var base = c
  var mods = modifiers
  if c in {'A' .. 'Z'}:
    base = toLowerAscii(c)
    mods.incl modShift
  else:
    for (shifted, unshifted) in usShifted:
      if shifted == c:
        base = unshifted
        mods.incl modShift
  let code = usKeyCode(base)
  if code < 0:
    raise newException(InputError, "no US-layout key types " & repr(c))
  KeyEvent(keyCode: code, flags: cgFlags(mods), text: $c)

proc namedKeyEvent*(name: string; modifiers: set[KeyModifier] = {}): KeyEvent =
  ## The event for a named key ("return", "left", …, `input.keyCodeFor`'s
  ## table), or for a single printable character given as its name ("a",
  ## "S"). A named key carries no text.
  if name.len == 1 and name[0] in {' ' .. '~'}:
    return charEvent(name[0], modifiers)
  KeyEvent(keyCode: keyCodeFor(name), flags: cgFlags(modifiers))

proc textEvents*(text: string): seq[KeyEvent] =
  ## One event per character of `text`. A character outside printable ASCII
  ## (a newline aside, which is Return) goes as key code 0 with its UTF-8 text
  ## set, which the target reads as typed text rather than as a key binding.
  var i = 0
  while i < text.len:
    let c = text[i]
    if c == '\n':
      result.add KeyEvent(keyCode: keyCodeFor("return"))
      inc i
    elif c == '\t':
      result.add KeyEvent(keyCode: keyCodeFor("tab"))
      inc i
    elif c in {' ' .. '~'}:
      result.add charEvent(c)
      inc i
    else:
      # One UTF-8 sequence: the lead byte says how long.
      let b = ord(c)
      let n =
        if (b and 0xE0) == 0xC0: 2
        elif (b and 0xF0) == 0xE0: 3
        elif (b and 0xF8) == 0xF0: 4
        else: 1
      let stop = min(text.len, i + n)
      result.add KeyEvent(keyCode: 0, text: text[i ..< stop])
      i = stop

# ---------------------------------------------------------------------------
# Pure: the wire format between this module and the helper
# ---------------------------------------------------------------------------

proc toHexBytes(s: string): string =
  for c in s: result.add toHex(ord(c), 2)

proc fromHexBytes(s: string): string =
  if s.len mod 2 != 0:
    raise newException(ValueError, "odd-length hex: " & s)
  var i = 0
  while i < s.len:
    result.add chr(parseHexInt(s[i .. i + 1]))
    i += 2

proc encodeKeyEvent*(e: KeyEvent): string =
  ## `<keyCode>:<flags hex>:<text as UTF-8 bytes in hex>`. Hex keeps a
  ## quote, a colon or a newline in the text from meaning anything to the
  ## helper's argument parser.
  $e.keyCode & ":" & toHex(e.flags, 8).toLowerAscii & ":" &
    toHexBytes(e.text).toLowerAscii

proc decodeKeyEvent*(s: string): KeyEvent =
  ## The inverse of `encodeKeyEvent`. Raises `ValueError` on a malformed field.
  let parts = s.split(':')
  if parts.len != 3:
    raise newException(ValueError, "a key event has three fields: " & s)
  KeyEvent(keyCode: parseInt(parts[0]),
           flags: uint64(parseHexInt(parts[1])),
           text: fromHexBytes(parts[2]))

proc buildInputHelperArgv*(mode: string; pid = 0;
                           events: openArray[KeyEvent] = [];
                           reportPath: string; delayMs = 0): seq[string] =
  ## The helper's command line. `mode` is `preflight`, `request` or `post`.
  result = @[mode, "--report", reportPath]
  if pid > 0: result.add @["--pid", $pid]
  if delayMs > 0: result.add @["--delay-ms", $delayMs]
  for e in events: result.add @["--event", encodeKeyEvent(e)]

# ---------------------------------------------------------------------------
# Pure: the report
# ---------------------------------------------------------------------------

proc inputStatusFromLabel*(label: string): InputStatus =
  ## Map the helper's `status=` word. An unrecognised word is `isUnknown`,
  ## never `isOk`.
  case label.strip()
  of "ok": isOk
  of "usage": isUsage
  of "target-not-found": isTargetNotFound
  of "denied": isDenied
  of "post-failed": isPostFailed
  else: isUnknown

proc parseInputReport*(text: string): InputReport =
  ## Parse the helper's `key=value` report. Unknown keys are ignored; a
  ## missing `status` is `isUnknown`.
  result = InputReport(status: isUnknown, code: -1, raw: text)
  for rawLine in text.splitLines:
    let line = rawLine.strip()
    if line.len == 0: continue
    let eq = line.find('=')
    if eq <= 0: continue
    let key = line[0 ..< eq]
    let val = line[eq + 1 .. ^1]
    template intVal(): int =
      (try: parseInt(val.strip()) except ValueError: 0)
    case key
    of "status": result.status = inputStatusFromLabel(val)
    of "code": result.code = intVal()
    of "mode": result.mode = val
    of "pid": result.pid = intVal()
    of "target_alive": result.targetAlive = val.strip() == "1"
    of "target_name": result.targetName = val
    of "post_event_access": result.postEventAccess = val.strip() == "1"
    of "ax_trusted": result.axTrusted = val.strip() == "1"
    of "events_requested": result.eventsRequested = intVal()
    of "events_posted": result.eventsPosted = intVal()
    of "message": result.message = val
    else: discard

proc delivered*(r: InputReport): bool =
  ## True only for a report that says every requested event was posted to a
  ## live target by a granted bundle.
  r.status == isOk and r.targetAlive and r.eventsRequested > 0 and
    r.eventsPosted == r.eventsRequested and
    (r.postEventAccess or r.axTrusted)

# ---------------------------------------------------------------------------
# Pure: the bundle
# ---------------------------------------------------------------------------

proc inputInfoPlist*(bundleId: string): string =
  ## The bundle's `Info.plist`. `LSUIElement`: no Dock icon, no app-switcher
  ## entry, and no activation that would move focus off the target.
  result = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>""" & bundleId & """</string>
  <key>CFBundleName</key><string>GuiAssertInput</string>
  <key>CFBundleDisplayName</key><string>GuiAssert Input</string>
  <key>CFBundleExecutable</key><string>""" & inputAppExecutable & """</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
"""

proc inputAppDir*(): string =
  ## Where `GuiAssertInput.app` is built: beside the capture bundle by default
  ## (`GUIASSERT_INPUT_APP_DIR` overrides), for the same reason — the grant is
  ## given against a path the user picks in System Settings.
  let envDir = getEnv("GUIASSERT_INPUT_APP_DIR")
  if envDir.len > 0: return envDir
  captureAppDir()

proc inputBundleId*(): string =
  let e = getEnv("GUIASSERT_INPUT_BUNDLE_ID")
  if e.len > 0: e else: defaultInputBundleId

proc inputAppPath*(): string =
  let envApp = getEnv("GUIASSERT_INPUT_APP")
  if envApp.len > 0: return envApp
  inputAppDir() / defaultInputAppName

proc inputGrantInstructions*(appPath = ""): string =
  ## The remedy for a `denied` report, to be done at the Mac's console.
  let app = if appPath.len > 0: appPath else: inputAppPath()
  "GuiAssertInput.app holds neither the PostEvent nor the Accessibility " &
    "grant, so macOS drops the events it posts. At the console of this Mac:\n" &
    "  1. Open System Settings > Privacy & Security > Accessibility.\n" &
    "  2. Click +, press Cmd+Shift+G and enter:\n       " & app & "\n" &
    "  3. Select GuiAssertInput.app, click Open, and switch it on.\n" &
    "  (`inputRequestAccess()` asks macOS to show the prompt instead.)\n" &
    "The grant survives rebuilds only when the bundle is signed with a real " &
    "identity; see screen_capture.nim's header."

proc inputHelperSource*(): string =
  ## Path to the bundled Swift source. Honors `GUIASSERT_INPUT_HELPER_SRC`.
  let envSrc = getEnv("GUIASSERT_INPUT_HELPER_SRC")
  if envSrc.len > 0: return envSrc
  currentSourcePath().parentDir / "helpers" / "input_post.swift"

# ---------------------------------------------------------------------------
# macOS: build, sign and run the bundle
# ---------------------------------------------------------------------------

proc requireMacosInput(what: string) =
  when hostOS != "macosx":
    raise newException(InputAppUnavailable,
      what & " is macOS-only (CGEventPostToPid). This host is " & hostOS & ".")
  else:
    discard

proc runTool(cmd: string; args: seq[string]; timeoutMs = 120_000):
    tuple[code: int, output: string] =
  var p: Process
  try:
    p = startProcess(command = cmd, args = args, options = {poStdErrToStdOut})
  except OSError as e:
    return (127, "cannot start " & cmd & ": " & e.msg)
  var code = -1
  try:
    code = p.waitForExit(timeoutMs)
  except OSError as e:
    p.close()
    return (-1, "waiting for " & cmd & " failed: " & e.msg)
  let output =
    try: p.outputStream().readAll()
    except IOError, OSError: ""
  p.close()
  (code, output)

proc resolveInputHelper*(): string =
  ## Compile (or reuse) the Swift helper binary.
  requireMacosInput("GuiAssert input")
  let prebuilt = getEnv("GUIASSERT_INPUT_HELPER")
  if prebuilt.len > 0:
    if fileExists(prebuilt): return prebuilt
    raise newException(InputAppUnavailable,
      "GUIASSERT_INPUT_HELPER points at " & prebuilt & " but no file is there.")
  try:
    compileSwiftHelper(inputHelperCacheName, inputHelperBinName,
                       inputHelperSource())
  except SwiftHelperError as e:
    raise newException(InputAppUnavailable, e.msg)

proc ensureInputApp*(force = false): string =
  ## Build, sign and return `GuiAssertInput.app`, as `ensureCaptureApp` does
  ## for the capture bundle: rebuilt only when the helper is newer than the
  ## bundled executable (or `force`), signed with
  ## `screen_capture.detectSigningIdentity()`, and refused when a rebuild no
  ## longer satisfies the designated requirement recorded at its first build —
  ## the one condition under which the console grant stops applying.
  requireMacosInput("GuiAssert input")
  let envApp = getEnv("GUIASSERT_INPUT_APP")
  if envApp.len > 0:
    if dirExists(envApp): return envApp
    raise newException(InputAppUnavailable,
      "GUIASSERT_INPUT_APP points at " & envApp & " but no bundle is there.")
  let helper = resolveInputHelper()
  let app = inputAppPath()
  let macosDir = app / "Contents" / "MacOS"
  let exe = macosDir / inputAppExecutable
  let plist = app / "Contents" / "Info.plist"
  let reqFile = app.parentDir / (defaultInputAppName & ".designated-requirement")
  let bundleId = inputBundleId()
  var needBuild = force or not fileExists(exe) or not fileExists(plist)
  if not needBuild:
    try:
      needBuild = getLastModificationTime(helper) > getLastModificationTime(exe)
    except OSError:
      needBuild = true
    if not needBuild and readFile(plist) != inputInfoPlist(bundleId):
      needBuild = true
  if needBuild:
    createDir(macosDir)
    writeFile(plist, inputInfoPlist(bundleId))
    copyFile(helper, exe)
    setFilePermissions(exe, {fpUserExec, fpUserRead, fpUserWrite,
                             fpGroupExec, fpGroupRead,
                             fpOthersExec, fpOthersRead})
    if adHocSigningRefused(app):
      raise newException(InputAppUnavailable, adHocRefusalMessage(app))
    let identity = detectSigningIdentity()
    let signArgs =
      if identity == "-":
        @["--force", "--sign", identity, "--identifier", bundleId, app]
      else:
        @["--force", "--sign", identity, "--identifier", bundleId,
          "--timestamp=none", "--options", "runtime", app]
    let (sc, so) = runTool("/usr/bin/codesign", signArgs, 180_000)
    if sc != 0:
      raise newException(InputAppUnavailable,
        "codesign failed for " & app & " with identity '" & identity &
        "' (" & $sc & "):\n" & so & codesignFailureRemedy(so))
    let dr = designatedRequirement(app)
    if dr.len == 0:
      raise newException(InputAppUnavailable,
        "could not read the designated requirement of " & app &
        " after signing; refusing to pretend the grant is durable.")
    if not fileExists(reqFile):
      writeFile(reqFile, dr & "\n")
    elif not satisfiesRequirement(app, readFile(reqFile).strip()):
      raise newException(InputAppUnavailable,
        "the rebuilt " & defaultInputAppName & " no longer satisfies the " &
        "designated requirement recorded at " & reqFile & ". Any grant " &
        "given to the previous build no longer applies. Current requirement:\n  " &
        dr & "\n\n" & inputGrantInstructions(app))
  app

proc runInputApp*(args: seq[string]; reportPath: string;
                  timeoutMs = 60_000): InputReport =
  ## Run the helper inside the signed bundle through `open -n -g -W -a`, and
  ## read its report. `-g` keeps the bundle from taking focus off the target.
  let app = ensureInputApp()
  removeFile(reportPath)
  var openArgs = @["-n", "-g", "-W", "-a", app, "--args"]
  for a in args: openArgs.add a
  let (code, output) = runTool("/usr/bin/open", openArgs, timeoutMs)
  if not fileExists(reportPath):
    result = InputReport(status: isUnknown, code: code)
    result.message = "the input bundle wrote no report at " & reportPath &
      "; `open` exited " & $code &
      (if output.len > 0: " with: " & output.strip() else: "") &
      ". The bundle is " & app
    return
  parseInputReport(readFile(reportPath))

proc withReport(mode: string; pid: int; events: openArray[KeyEvent];
                delayMs, timeoutMs: int): InputReport =
  let dir = createTempDir("gui_assert_input_", "")
  defer: removeDir(dir)
  let reportPath = dir / ("report_" & mode & ".txt")
  runInputApp(buildInputHelperArgv(mode, pid, events, reportPath, delayMs),
              reportPath, timeoutMs)

proc inputPreflight*(timeoutMs = 60_000): InputReport =
  ## Ask the bundle which grants it holds. Posts nothing.
  requireMacosInput("inputPreflight")
  withReport("preflight", 0, [], 0, timeoutMs)

proc inputRequestAccess*(timeoutMs = 120_000): InputReport =
  ## Ask macOS to prompt for the bundle's grants (`CGRequestPostEventAccess`,
  ## `AXIsProcessTrustedWithOptions`). The prompt appears at the console.
  requireMacosInput("inputRequestAccess")
  withReport("request", 0, [], 0, timeoutMs)

proc raiseForInputReport(r: InputReport) =
  if r.delivered: return
  var msg = "GuiAssert input to pid " & $r.pid & " failed: status=" &
            $r.status & " code=" & $r.code & " posted=" & $r.eventsPosted &
            "/" & $r.eventsRequested & " post_event_access=" &
            (if r.postEventAccess: "1" else: "0") & " ax_trusted=" &
            (if r.axTrusted: "1" else: "0")
  if r.message.len > 0: msg &= "\n  " & r.message
  case r.status
  of isDenied:
    var e = newException(InputAppDenied, msg & "\n\n" & inputGrantInstructions())
    e.report = r
    raise e
  of isTargetNotFound:
    var e = newException(InputTargetNotFound, msg)
    e.report = r
    raise e
  else:
    var e = newException(InputAppError, msg)
    e.report = r
    raise e

proc postKeys*(pid: int; events: openArray[KeyEvent]; delayMs = 20;
               timeoutMs = 60_000): InputReport =
  ## Post `events` (each a key down and up) to the process `pid`. Returns the
  ## report when every event was delivered; raises `InputAppDenied`,
  ## `InputTargetNotFound` or `InputAppError` otherwise, with the report
  ## attached.
  requireMacosInput("postKeys")
  if events.len == 0:
    raise newException(ValueError, "postKeys: no events")
  result = withReport("post", pid, events, delayMs, timeoutMs)
  raiseForInputReport(result)

proc typeTextTo*(pid: int; text: string; delayMs = 20): InputReport =
  ## Type `text` into the process `pid`.
  postKeys(pid, textEvents(text), delayMs)

proc pressKeyTo*(pid: int; name: string; modifiers: set[KeyModifier] = {}):
    InputReport =
  ## Press one named key (with modifiers) in the process `pid`.
  postKeys(pid, [namedKeyEvent(name, modifiers)])
