// zfs-import-watcher
//
// Watches for disk attach events via DiskArbitration and imports any available
// ZFS pools. Designed to run as a root LaunchDaemon so zpool works without sudo.
// If a pool requires forced import (was not cleanly exported), a native macOS
// dialog is shown in the logged-in user's session before proceeding.
//
// Compile:
//   swiftc -framework DiskArbitration -framework Foundation \
//     zfs-import-watcher.swift -o zfs-import-watcher
//
// Install:
//   sudo cp zfs-import-watcher /usr/local/bin/
//   sudo cp com.bixu.zfs.import-watcher.plist /Library/LaunchDaemons/
//   sudo launchctl bootstrap system /Library/LaunchDaemons/com.bixu.zfs.import-watcher.plist

import DiskArbitration
import Foundation

let zpool: String = {
  let candidates = [
    "/usr/local/bin/zpool",
    "/usr/local/zfs/bin/zpool",
    "/opt/homebrew/bin/zpool",
    "/opt/local/bin/zpool",
  ]
  if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
    return found
  }
  log("zpool not found in any known location: \(candidates.joined(separator: ", "))")
  exit(1)
}()
let logPath = "/var/log/zfs-import.log"

// MARK: - Logging

func log(_ message: String) {
  let formatter = DateFormatter()
  formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
  let line = "[\(formatter.string(from: Date()))] \(message)\n"
  guard let data = line.data(using: .utf8) else { return }
  if let handle = FileHandle(forWritingAtPath: logPath) {
    handle.seekToEndOfFile()
    handle.write(data)
    handle.closeFile()
  } else {
    FileManager.default.createFile(atPath: logPath, contents: data)
  }
}

// MARK: - Process helpers

@discardableResult
func run(_ executable: String, _ args: [String]) -> (output: String, exitCode: Int32) {
  let task = Process()
  task.executableURL = URL(fileURLWithPath: executable)
  task.arguments = args
  let pipe = Pipe()
  task.standardOutput = pipe
  task.standardError = pipe
  do {
    try task.run()
    task.waitUntilExit()
  } catch {
    return ("launch error: \(error)", 1)
  }
  let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
  return (output, task.terminationStatus)
}

// MARK: - Force-import dialog

func consoleUserUID() -> String? {
  let (output, exit) = run("/usr/bin/stat", ["-f", "%u", "/dev/console"])
  guard exit == 0 else { return nil }
  let uid = output.trimmingCharacters(in: .whitespacesAndNewlines)
  // Validate strictly numeric to prevent injection via launchctl asuser argument
  guard !uid.isEmpty, uid.allSatisfy({ $0.isNumber }) else { return nil }
  return uid
}

func confirmForceImport(poolName: String) -> Bool {
  guard let uid = consoleUserUID() else {
    log("Could not determine console user — skipping force dialog")
    return false
  }
  // Sanitize pool name to valid ZFS characters only to prevent AppleScript injection
  let safeName = poolName.filter { $0.isLetter || $0.isNumber || "-_.:".contains($0) }
  let script = """
    display dialog "ZFS pool '\(safeName)' was not cleanly exported and requires \
    a forced import. This is safe if no other system is using the pool.\n\nProceed \
    with forced import?" buttons {"Cancel", "Import Anyway"} \
    default button "Cancel" with icon caution
    """
  let (_, exit) = run("/bin/launchctl", ["asuser", uid, "/usr/bin/osascript", "-e", script])
  return exit == 0
}

// MARK: - Pool import logic

// Run zpool in the console user's session context so IOKit pool discovery works.
// The process retains root privileges — launchctl asuser only changes the
// Mach bootstrap / audit session, not the UID.
func zpoolAsUser(_ args: [String]) -> (output: String, exitCode: Int32) {
  guard let uid = consoleUserUID() else {
    log("No console user — running zpool directly")
    return run(zpool, args)
  }
  return run("/bin/launchctl", ["asuser", uid, zpool] + args)
}

func importPools(retriesLeft: Int = 60, queue: DispatchQueue) {
  let (output, exitCode) = zpoolAsUser(["import", "-a"])
  let stderr = output.trimmingCharacters(in: .whitespacesAndNewlines)

  if exitCode == 0 {
    let (listOutput, _) = run(zpool, ["list", "-H", "-o", "name"])
    let pools = listOutput.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    if !pools.isEmpty {
      log("Pools imported: \(pools.joined(separator: ", "))")
      return
    }
    // Exited cleanly but nothing imported yet — disks may still be settling
  }

  let needsForce =
    stderr.contains("use 'zpool import -f'")
    || stderr.contains("was previously in use")
    || stderr.contains("use the '-f' flag")

  if needsForce {
    let poolName: String
    let pattern = #"cannot import '([^']+)'"#
    if let range = stderr.range(of: pattern, options: .regularExpression),
      let nameRange = stderr[range].range(of: #"'([^']+)'"#, options: .regularExpression)
    {
      poolName = String(stderr[range][nameRange]).replacingOccurrences(of: "'", with: "")
    } else {
      poolName = "detected pool"
    }
    log("Pool '\(poolName)' requires forced import — prompting user")
    if confirmForceImport(poolName: poolName) {
      log("User confirmed — importing with -f")
      let (forceOutput, forceExit) = zpoolAsUser(["import", "-f", "-a"])
      if forceExit == 0 {
        let (listOutput, _) = run(zpool, ["list", "-H", "-o", "name"])
        let pools = listOutput.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        log("Force import succeeded. Pools: \(pools.joined(separator: ", "))")
      } else {
        log("Force import failed: \(forceOutput.trimmingCharacters(in: .whitespacesAndNewlines))")
      }
    } else {
      log("User cancelled forced import of '\(poolName)'")
    }
    return
  }

  guard retriesLeft > 0 else {
    log("No ZFS pools found after retries — giving up")
    return
  }
  log("No pools yet — retrying in 1s (\(retriesLeft) left)")
  queue.asyncAfter(deadline: .now() + 1.0) {
    importPools(retriesLeft: retriesLeft - 1, queue: queue)
  }
}

// MARK: - Disk Arbitration watcher

final class Watcher {
  private let queue = DispatchQueue(label: "com.bixu.zfs.import", qos: .utility)
  private var lastFired: Date = .distantPast
  // Debounce: multi-disk arrays fire one event per disk — coalesce into one import run
  private let debounce: TimeInterval = 5.0

  func start() {
    guard let session = DASessionCreate(kCFAllocatorDefault) else {
      log("Failed to create DiskArbitration session — exiting")
      exit(1)
    }

    let selfPtr = Unmanaged.passUnretained(self).toOpaque()

    DARegisterDiskAppearedCallback(
      session,
      nil,  // match all disks
      { _, context in
        let watcher = Unmanaged<Watcher>.fromOpaque(context!).takeUnretainedValue()
        watcher.diskAppeared()
      },
      selfPtr
    )

    DASessionSetDispatchQueue(session, queue)
    log("ZFS import watcher started")
    RunLoop.main.run()
  }

  private func diskAppeared() {
    let now = Date()
    guard now.timeIntervalSince(lastFired) > debounce else { return }
    lastFired = now
    log("Disk attached — attempting zpool import -a")
    queue.asyncAfter(deadline: .now() + 2.0) {
      importPools(queue: self.queue)
    }
  }
}

Watcher().start()
