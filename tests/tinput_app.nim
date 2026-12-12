## GuiAssertInput.app's pure parts: key events, the wire format, the helper's
## argv, the report parser and the bundle's Info.plist. No subprocess, no
## macOS: these run on every host. The bundle itself is exercised on a Mac,
## with the grant given at its console.

import std/[os, strutils, tempfiles, unittest]
import ../src/gui_assert/input
import ../src/gui_assert/input_app
import ../src/gui_assert/screen_capture

suite "input_app: CGEventFlags":

  test "no modifiers is no flag":
    check cgFlags({}) == 0'u64

  test "each modifier is its CGEventFlags bit":
    check cgFlags({modShift}) == 0x0002_0000'u64
    check cgFlags({modControl}) == 0x0004_0000'u64
    check cgFlags({modOption}) == 0x0008_0000'u64
    check cgFlags({modCommand}) == 0x0010_0000'u64

  test "modifiers combine":
    check cgFlags({modCommand, modShift}) == 0x0012_0000'u64

suite "input_app: key events":

  test "a lower-case letter is its US key code and its character":
    let e = charEvent('a')
    check e.keyCode == 0
    check e.flags == 0'u64
    check e.text == "a"

  test "an upper-case letter adds Shift and keeps its character":
    let e = charEvent('S')
    check e.keyCode == 1
    check e.flags == cgFlagShift
    check e.text == "S"

  test "a shifted symbol is its unshifted key with Shift":
    let e = charEvent('!')
    check e.keyCode == 18      # the '1' key
    check e.flags == cgFlagShift
    check e.text == "!"

  test "a named key carries no text":
    let e = namedKeyEvent("return")
    check e.keyCode == 36
    check e.text == ""

  test "a named key with modifiers":
    let e = namedKeyEvent("left", {modShift, modOption})
    check e.keyCode == 123
    check e.flags == (cgFlagShift or cgFlagAlternate)

  test "a one-character name is that character's key":
    let e = namedKeyEvent("s", {modCommand})
    check e.keyCode == 1
    check e.flags == cgFlagCommand
    check e.text == "s"

  test "an unknown key name is refused":
    expect InputError:
      discard namedKeyEvent("nosuchkey")

  test "text becomes one event per character, newline and tab as keys":
    let es = textEvents("Hi!\n\t")
    check es.len == 5
    check es[0].keyCode == 4 and es[0].flags == cgFlagShift and es[0].text == "H"
    check es[1].keyCode == 34 and es[1].text == "i"
    check es[2].keyCode == 18 and es[2].text == "!"
    check es[3].keyCode == 36 and es[3].text == ""
    check es[4].keyCode == 48 and es[4].text == ""

  test "a non-ASCII character goes whole, as text":
    let es = textEvents("aé€")
    check es.len == 3
    check es[1].keyCode == 0 and es[1].text == "é"
    check es[2].text == "€"

suite "input_app: the wire format":

  test "an event encodes as code, flags hex, text hex":
    check encodeKeyEvent(KeyEvent(keyCode: 36)) == "36:00000000:"
    check encodeKeyEvent(charEvent('S')) == "1:00020000:53"

  test "encode and decode are inverse, text that would break a parser included":
    for e in [KeyEvent(keyCode: 0, flags: cgFlagCommand or cgFlagShift,
                       text: "a:b\"c\n"),
              KeyEvent(keyCode: 0, text: "€"),
              namedKeyEvent("pagedown", {modControl})]:
      let d = decodeKeyEvent(encodeKeyEvent(e))
      check d == e

  test "a malformed event is refused":
    expect ValueError:
      discard decodeKeyEvent("36:0")
    expect ValueError:
      discard decodeKeyEvent("36:0:abc")

  test "post argv names the report, the pid, the delay and every event":
    let argv = buildInputHelperArgv("post", 4242,
                                    [charEvent('a'), namedKeyEvent("return")],
                                    "/r/report.txt", 15)
    check argv == @["post", "--report", "/r/report.txt", "--pid", "4242",
                    "--delay-ms", "15", "--event", "0:00000000:61",
                    "--event", "36:00000000:"]

  test "preflight argv has no pid and no event":
    check buildInputHelperArgv("preflight", reportPath = "/r") ==
      @["preflight", "--report", "/r"]

suite "input_app: the report":

  test "a delivered post":
    let r = parseInputReport("mode=post\npid=4242\nevents_requested=3\n" &
      "target_alive=1\ntarget_name=codetracer-gpui\npost_event_access=1\n" &
      "ax_trusted=0\nevents_posted=3\nstatus=ok\ncode=0\n")
    check r.status == isOk
    check r.pid == 4242
    check r.targetName == "codetracer-gpui"
    check r.postEventAccess and not r.axTrusted
    check r.eventsPosted == 3
    check r.delivered

  test "a denial is not delivered":
    let r = parseInputReport("mode=post\npid=7\nevents_requested=1\n" &
      "target_alive=1\npost_event_access=0\nax_trusted=0\nevents_posted=0\n" &
      "status=denied\ncode=4\nmessage=neither PostEvent nor Accessibility\n")
    check r.status == isDenied
    check not r.delivered
    check r.message.startsWith("neither")

  test "an ok status with fewer events posted than requested is not delivered":
    let r = parseInputReport("status=ok\ntarget_alive=1\npost_event_access=1\n" &
      "events_requested=3\nevents_posted=2\n")
    check not r.delivered

  test "an ok status without a grant on record is not delivered":
    let r = parseInputReport("status=ok\ntarget_alive=1\nevents_requested=1\n" &
      "events_posted=1\n")
    check not r.delivered

  test "an unknown or missing status is never ok":
    check parseInputReport("status=fine\n").status == isUnknown
    check parseInputReport("pid=1\n").status == isUnknown
    check inputStatusFromLabel("target-not-found") == isTargetNotFound
    check inputStatusFromLabel("post-failed") == isPostFailed
    check inputStatusFromLabel("usage") == isUsage

suite "input_app: the bundle":

  test "Info.plist names the bundle id and the executable, and stays out of the Dock":
    let p = inputInfoPlist("com.example.input")
    check "<string>com.example.input</string>" in p
    check "<string>" & inputAppExecutable & "</string>" in p
    check "<key>LSUIElement</key><true/>" in p

  test "the default bundle id is GuiAssert's input bundle":
    check defaultInputBundleId == "com.metacraft-labs.guiassert.input"

  test "the Swift helper speaks the same wire format and report keys":
    # The helper is compiled only on a Mac; its source is checked here so a
    # renamed key cannot drift away from `parseInputReport` unnoticed.
    let src = readFile(inputHelperSource())
    for key in ["\"status\"", "\"code\"", "\"pid\"", "\"target_alive\"",
                "\"target_name\"", "\"post_event_access\"", "\"ax_trusted\"",
                "\"events_requested\"", "\"events_posted\"", "\"message\""]:
      check key in src
    for word in ["\"ok\"", "\"usage\"", "\"target-not-found\"", "\"denied\"",
                 "\"post-failed\""]:
      check word in src
    check "postToPid" in src
    check "CGPreflightPostEventAccess" in src
    check "AXIsProcessTrusted" in src
    check "--event" in src and "--pid" in src and "--report" in src

  test "running the bundle off macOS is refused, not skipped":
    when hostOS != "macosx":
      expect InputAppUnavailable:
        discard inputPreflight()
      expect InputAppUnavailable:
        discard postKeys(1, [charEvent('a')])
    else:
      check fileExists(inputHelperSource())

suite "input_app: no silent ad-hoc bundle":

  test "a locked keychain's codesign failure names its remedy":
    let r = codesignFailureRemedy("GuiAssertInput.app: errSecInternalComponent")
    check "locked keychain" in r
    check "security unlock-keychain" in r
    check codesignFailureRemedy("some other failure") == ""

  test "no identity is refused unless ad-hoc is asked for":
    let saved = getEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY")
    defer: putEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY", saved)
    putEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY", "-")
    check not adHocSigningRefused("/x/GuiAssertInput.app")
    when hostOS != "macosx":
      # No `security` here, so no identity: refused unless asked for.
      delEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY")
      check adHocSigningRefused("/x/GuiAssertInput.app")
    check "GUIASSERT_CAPTURE_SIGN_IDENTITY=-" in adHocRefusalMessage("/x/A.app")

suite "helper bundles: never modified in place, rebuilt only for new content":

  test "an identical helper recompiled later does not need a rebuild":
    let dir = createTempDir("gui_assert_bundle_", "")
    defer: removeDir(dir)
    writeFile(dir / "a", "helper bytes")
    sleep(20)
    writeFile(dir / "b", "helper bytes")   # newer, same content
    let da = helperDigest(dir / "a")
    check da.len > 0
    check da == helperDigest(dir / "b")
    check not bundleNeedsBuild(false, true, "plist", "plist", da,
                               helperDigest(dir / "b"))

  test "new content, a changed plist, a missing executable or force rebuild":
    check bundleNeedsBuild(false, true, "p", "p", "x", "y")
    check bundleNeedsBuild(false, true, "p", "q", "x", "x")
    check bundleNeedsBuild(false, false, "p", "p", "x", "x")
    check bundleNeedsBuild(true, true, "p", "p", "x", "x")
    check bundleNeedsBuild(false, true, "p", "p", "", "x")

  test "a failed signature leaves the installed bundle exactly as it was":
    # A real failure, not a mock: off macOS `codesign` does not exist, so the
    # signature step fails after the staging copy was assembled.
    let dir = createTempDir("gui_assert_bundle_", "")
    defer: removeDir(dir)
    let app = dir / "Installed.app"
    createDir(app / "Contents" / "MacOS")
    writeFile(app / "Contents" / "MacOS" / "exe", "the granted executable")
    writeFile(app / "Contents" / "Info.plist", "old plist")
    writeFile(dir / "helper", "a newer helper")
    let saved = getEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY")
    defer: putEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY", saved)
    putEnv("GUIASSERT_CAPTURE_SIGN_IDENTITY", "-")
    when hostOS != "macosx":
      expect BundleInstallError:
        discard installSignedBundle(app, dir / "helper", "exe", "new plist",
          "com.example.t", dir / "req", dir / "digest", "grant text")
      check readFile(app / "Contents" / "MacOS" / "exe") == "the granted executable"
      check readFile(app / "Contents" / "Info.plist") == "old plist"
      check not dirExists(app & ".staging")
      check not fileExists(dir / "digest")
