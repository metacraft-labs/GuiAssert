// input_post.swift — GuiAssertInput.app's executable: key events posted to ONE
// process with CGEventPostToPid, answered through a --report file.
//
//   input_post preflight --report <path>
//   input_post request   --report <path>
//   input_post post      --report <path> --pid <pid> [--delay-ms <n>]
//                        --event <keyCode>:<flags hex>:<utf8 hex> ...
//
// The wire format and the report keys are `gui_assert/input_app.nim`'s; that
// module's tests hold the two in step. Run inside the signed bundle (launched
// by `open`), so the bundle, not the caller's terminal, is the process TCC
// judges.
//
// A CGEvent posted without the grant is dropped with no error, so `post`
// refuses as `denied` when neither CGPreflightPostEventAccess() nor
// AXIsProcessTrusted() holds, instead of reporting events it cannot deliver.

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

var report: [(String, String)] = []
var reportPath = ""

func put(_ key: String, _ value: String) {
  // One line per key: a value never carries a newline into the report.
  report.append((key, value.replacingOccurrences(of: "\n", with: " ")))
}

func finish(_ status: String, _ code: Int32, _ message: String = "") -> Never {
  put("status", status)
  put("code", String(code))
  if !message.isEmpty { put("message", message) }
  let text = report.map { "\($0.0)=\($0.1)" }.joined(separator: "\n") + "\n"
  if !reportPath.isEmpty {
    do {
      try text.write(toFile: reportPath, atomically: true, encoding: .utf8)
    } catch {
      FileHandle.standardError.write("cannot write \(reportPath): \(error)\n".data(using: .utf8)!)
      exit(5)
    }
  } else {
    FileHandle.standardError.write(text.data(using: .utf8)!)
  }
  exit(code)
}

struct KeyEventSpec {
  let keyCode: CGKeyCode
  let flags: CGEventFlags
  let text: String
}

func hexBytes(_ s: Substring) -> [UInt8]? {
  if s.count % 2 != 0 { return nil }
  var out: [UInt8] = []
  var i = s.startIndex
  while i < s.endIndex {
    let j = s.index(i, offsetBy: 2)
    guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
    out.append(b)
    i = j
  }
  return out
}

func parseEvent(_ s: String) -> KeyEventSpec? {
  let parts = s.split(separator: ":", omittingEmptySubsequences: false)
  guard parts.count == 3,
        let code = UInt16(parts[0]),
        let flags = UInt64(parts[1], radix: 16),
        let bytes = hexBytes(parts[2]),
        let text = String(bytes: bytes, encoding: .utf8)
  else { return nil }
  return KeyEventSpec(keyCode: code, flags: CGEventFlags(rawValue: flags), text: text)
}

// --- arguments ---------------------------------------------------------------

let argv = Array(CommandLine.arguments.dropFirst())
guard let mode = argv.first else { finish("usage", 2, "no mode") }
put("mode", mode)
var pid: pid_t = 0
var delayMs: UInt32 = 0
var events: [KeyEventSpec] = []
var i = 1
while i < argv.count {
  let a = argv[i]
  let v = i + 1 < argv.count ? argv[i + 1] : nil
  switch a {
  case "--report":
    guard let v = v else { finish("usage", 2, "--report needs a path") }
    reportPath = v
  case "--pid":
    guard let v = v, let p = Int32(v), p > 0 else { finish("usage", 2, "--pid needs a positive pid") }
    pid = p
  case "--delay-ms":
    guard let v = v, let d = UInt32(v) else { finish("usage", 2, "--delay-ms needs a count") }
    delayMs = d
  case "--event":
    guard let v = v, let e = parseEvent(v) else {
      finish("usage", 2, "malformed --event \(v ?? "")")
    }
    events.append(e)
  default:
    finish("usage", 2, "unknown argument \(a)")
  }
  i += 2
}

// --- the grants, recorded on every path -------------------------------------

func recordGrants() -> (post: Bool, ax: Bool) {
  let post = CGPreflightPostEventAccess()
  let ax = AXIsProcessTrusted()
  put("post_event_access", post ? "1" : "0")
  put("ax_trusted", ax ? "1" : "0")
  return (post, ax)
}

switch mode {
case "preflight":
  _ = recordGrants()
  finish("ok", 0)

case "request":
  let post = CGRequestPostEventAccess()
  let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
  let ax = AXIsProcessTrustedWithOptions(opts)
  put("post_event_access", post ? "1" : "0")
  put("ax_trusted", ax ? "1" : "0")
  finish("ok", 0)

case "post":
  put("pid", String(pid))
  put("events_requested", String(events.count))
  if pid <= 0 { finish("usage", 2, "post needs --pid") }
  if events.isEmpty { finish("usage", 2, "post needs at least one --event") }
  // The target first: a dead pid is not a permission problem.
  let alive = kill(pid, 0) == 0 || errno == EPERM
  put("target_alive", alive ? "1" : "0")
  if let app = NSRunningApplication(processIdentifier: pid) {
    put("target_name", app.localizedName ?? app.executableURL?.lastPathComponent ?? "")
  }
  if !alive { put("events_posted", "0"); finish("target-not-found", 6, "no process \(pid)") }
  let grants = recordGrants()
  if !grants.post && !grants.ax {
    put("events_posted", "0")
    finish("denied", 4, "neither PostEvent nor Accessibility is granted to this bundle")
  }
  guard let source = CGEventSource(stateID: .hidSystemState) else {
    put("events_posted", "0")
    finish("post-failed", 7, "CGEventSource(stateID: .hidSystemState) returned nil")
  }
  var posted = 0
  for e in events {
    for down in [true, false] {
      guard let ev = CGEvent(keyboardEventSource: source, virtualKey: e.keyCode, keyDown: down) else {
        put("events_posted", String(posted))
        finish("post-failed", 7, "CGEvent(keyboardEventSource:) returned nil for key \(e.keyCode)")
      }
      ev.flags = e.flags
      if !e.text.isEmpty {
        let units = Array(e.text.utf16)
        units.withUnsafeBufferPointer { buf in
          ev.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
        }
      }
      ev.postToPid(pid)
    }
    posted += 1
    if delayMs > 0 { usleep(delayMs * 1000) }
  }
  put("events_posted", String(posted))
  finish("ok", 0)

default:
  finish("usage", 2, "unknown mode \(mode)")
}
