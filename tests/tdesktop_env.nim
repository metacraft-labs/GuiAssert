## GUIENV-M1 — the target interface's pure parts, with no compositor:
## PPM decoding (what `grim -t ppm` writes), rectangle helpers, and the
## base contract's NAMED refusal (`EnvError` carrying target and
## operation) for an operation a backend does not implement; and, on
## Linux, the real sway and GNOME targets refusing by name every operation
## that needs their session while they are not started (nothing is started
## here: no compositor, display or session bus is needed).
##
## MOCKS: one, justified. `NoBackend` is a target that implements nothing,
## so that the base methods' refusals are observable; it stands in for no
## real component — it IS the case under test ("a backend that cannot do
## X fails by name").

import std/[strutils, unittest]
import gui_assert/desktop_env

type NoBackend = ref object of TargetEnvironment

suite "GUIENV-M1 — target interface":

  test "a binary PPM decodes, comments and all":
    let ppm = "P6\n# made by a test\n2 1\n255\n" & "\x01\x02\x03\xfe\xfd\xfc"
    let img = decodePpm(ppm)
    check img.width == 2 and img.height == 1
    check img.pixel(0, 0) == (1'u8, 2'u8, 3'u8)
    check img.pixel(1, 0) == (254'u8, 253'u8, 252'u8)

  test "a malformed PPM is refused, not misread":
    expect ValueError: discard decodePpm("P3\n1 1\n255\n0 0 0")
    expect ValueError: discard decodePpm("P6\n2 2\n255\n\x00\x00\x00")
    expect ValueError: discard decodePpm("P6\n1 1\n65535\n\x00\x00\x00\x00\x00\x00")

  test "rectangles":
    let r = Rect(x: 10, y: 20, w: 100, h: 50)
    check r.center == (60, 45)
    check r.contains((10, 20)) and not r.contains((110, 20))
    check $r == "100x50+10+20"

  test "an unimplemented operation fails by name":
    let t = NoBackend(name: "none")
    try:
      discard t.windows()
      fail()
    except EnvError as e:
      check e.target == "none"
      check e.operation == "windows"

  test "spawn refuses a target that is not started":
    let t = NoBackend(name: "none")
    expect EnvError: discard t.spawn(@["true"])

when defined(linux):
  import gui_assert/desktop_env/[gnome, sway]

  proc refusal(op: proc ()): ref EnvError =
    ## The `EnvError` that `op` raises, or nil when it returns normally.
    try: op()
    except EnvError as e: return e

  suite "GUIENV-M1 — a backend target that is not started":
    # A target gets its session (and so the bus `configure` writes through)
    # from `start`; before that, `configure` must fail by name as `fact`,
    # `windows` and `spawn` do, not reach for a session that does not exist.
    let targets = @[
      ("sway", TargetEnvironment(newSwayTarget())),
      ("sway", TargetEnvironment(attachSwayTarget(allowConfigure = true))),
      ("gnome", TargetEnvironment(newGnomeTarget())),
      ("gnome", TargetEnvironment(attachGnomeTarget(allowConfigure = true)))]

    test "configure refuses by name":
      for (name, t) in targets:
        let e = refusal(proc () = t.configure("buttonLayout", ":close"))
        check e != nil
        if e != nil:
          check e.target == name
          check e.operation == "configure buttonLayout"
          check "not started" in e.msg
        check t.changedSettings.len == 0

    test "control: fact refuses by name":
      for (name, t) in targets:
        let e = refusal(proc () = discard t.fact("buttonLayout"))
        check e != nil
        if e != nil:
          check e.target == name
          check e.operation == "fact buttonLayout"

    test "GNOME's window operations refuse by name":
      let w = EnvWindow(appId: "absent", pid: 1)
      for t in [newGnomeTarget(), attachGnomeTarget(allowConfigure = true)]:
        for (operation, op) in [
            ("placeWindow", proc () = t.placeWindow(w, 0, 0)),
            ("setFullscreen", proc () = t.setFullscreen(w, true)),
            ("focusWindow", proc () = t.focusWindow(w)),
            ("eval", proc () = discard t.eval("1"))]:
          let e = refusal(op)
          check e != nil
          if e != nil:
            check e.target == "gnome"
            check e.operation == operation
