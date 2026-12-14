import BridgeProcess
import BridgeServiceCore
import Crypto
import Foundation

/// Explicitly enabled completion-notification producer. Disabled unless the operator places
/// `notification-integration.json` in the service data directory. The receiver is launched as
/// a short-lived isolated child over private inherited pipes; no listening socket, shared
/// secret, or shell is involved.
struct CompletionNotificationIntegration: Sendable {
  let projectIDs: [String]
  let transport: CompletionNotificationPipeTransport

  private struct Manifest: Decodable {
    let project_ids: [String]
    let python_path: String
    let receiver_path: String
    let settings_path: String
    let runtime_path: String
  }

  private struct Settings: Decodable {
    let project_ids: [String]
  }

  private static let projectPattern = "^prj-[A-Za-z0-9_-]{1,124}$"

  static func load(dataRoot: URL) throws -> CompletionNotificationIntegration? {
    let manifestURL = dataRoot.appendingPathComponent(
      "notification-integration.json", isDirectory: false)
    guard FileManager.default.fileExists(atPath: manifestURL.path) else { return nil }
    let data = try Data(contentsOf: manifestURL)
    guard data.count <= 16_384 else { throw PipeError.invalidConfiguration }
    let manifest = try JSONDecoder().decode(Manifest.self, from: data)
    guard !manifest.project_ids.isEmpty, manifest.project_ids.count <= 50,
      Set(manifest.project_ids).count == manifest.project_ids.count,
      manifest.project_ids.allSatisfy({
        $0.range(of: projectPattern, options: .regularExpression) != nil
      })
    else {
      throw PipeError.invalidConfiguration
    }
    let pythonURL = try checked(manifest.python_path, directory: false)
    let receiverURL = try checked(manifest.receiver_path, directory: false)
    let settingsURL = try checked(manifest.settings_path, directory: false)
    let runtimeURL = try checked(manifest.runtime_path, directory: true)
    let root = try canonical(dataRoot)
    guard receiverURL.lastPathComponent == "notification_ingest_stdio.py",
      settingsURL.lastPathComponent == "notification-settings.json",
      settingsURL.deletingLastPathComponent().path == root.path,
      runtimeURL.lastPathComponent == "notification-runtime",
      runtimeURL.deletingLastPathComponent().path == root.path
    else {
      throw PipeError.invalidConfiguration
    }
    let settingsData = try Data(contentsOf: settingsURL)
    guard settingsData.count <= 16_384 else { throw PipeError.invalidConfiguration }
    let settings = try JSONDecoder().decode(Settings.self, from: settingsData)
    guard Set(settings.project_ids) == Set(manifest.project_ids) else {
      throw PipeError.invalidConfiguration
    }
    return CompletionNotificationIntegration(
      projectIDs: manifest.project_ids,
      transport: CompletionNotificationPipeTransport(
        pythonURL: pythonURL, receiverURL: receiverURL,
        settingsURL: settingsURL, runtimeURL: runtimeURL
      )
    )
  }

  private static func canonical(_ url: URL) throws -> URL {
    let resolved = url.resolvingSymlinksInPath().standardizedFileURL
    guard url.isFileURL else { throw PipeError.invalidConfiguration }
    return resolved
  }

  private static func checked(_ path: String, directory: Bool) throws -> URL {
    let isAbsolute =
      path.hasPrefix("/")
      || path.range(
        of: "^[A-Za-z]:[\\\\/]", options: .regularExpression) != nil
    guard isAbsolute, !path.contains("\0") else { throw PipeError.invalidConfiguration }
    let url = URL(fileURLWithPath: path)
    let resolved = try canonical(url)
    guard resolved.path == url.standardizedFileURL.path else {
      throw PipeError.invalidConfiguration
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
      isDirectory.boolValue == directory, !resolved.path.isEmpty
    else {
      throw PipeError.invalidConfiguration
    }
    return resolved
  }
}

struct CompletionNotificationPipeTransport: Sendable {
  let pythonURL: URL
  let receiverURL: URL
  let settingsURL: URL
  let runtimeURL: URL

  func deliver(_ notice: BridgeCompletionNotice) async throws -> Bool {
    try await Task.detached(priority: .utility) {
      try self.deliverBlocking(notice)
    }.value
  }

  private func deliverBlocking(_ notice: BridgeCompletionNotice) throws -> Bool {
    guard pythonURL.isFileURL, receiverURL.isFileURL, settingsURL.isFileURL,
      runtimeURL.isFileURL
    else {
      throw PipeError.invalidConfiguration
    }
    let input = try JSONEncoder().encode(notice)
    guard !input.isEmpty, input.count <= 8192 else { throw PipeError.invalidRecord }
    let output = BoundedProcessOutputCollector(maximumBytes: 8192)
    let allowedEnvironment = Set([
      "SYSTEMROOT", "WINDIR", "TEMP", "TMP", "LANG", "LC_ALL",
    ])
    var environment: [String: String] = [:]
    for (key, value) in ProcessInfo.processInfo.environment
    where allowedEnvironment.contains(key.uppercased()) {
      environment[key] = value
    }
    let child = try ManagedStdioProcess(
      argv: [
        pythonURL.path, "-I", "-B", receiverURL.path,
        "--settings", settingsURL.path, "--runtime-dir", runtimeURL.path,
      ],
      workingDirectory: receiverURL.deletingLastPathComponent().path,
      environment: environment,
      mergeStandardError: false,
      onStandardOutput: { output.append($0) },
      onStandardError: { _ in }
    )
    defer {
      if !child.isProcessTreeStopped() {
        _ = child.terminateProcessTreeAndWait(
          gracePeriod: .seconds(1), killWait: .seconds(2))
      }
      child.close()
    }
    try child.writeStdin(input, timeout: .seconds(2))
    child.closeStdin()
    guard child.waitForExit(timeout: .seconds(12)) == .exited(0) else {
      throw PipeError.childFailed
    }
    child.drainRemainingOutput(timeout: .seconds(1))
    let snapshot = output.snapshot()
    guard !snapshot.truncated else { throw PipeError.invalidAcknowledgement }
    struct Acknowledgement: Decodable {
      let accepted: Bool
      let eventId: String
      let project_id: String
      let task_id: String
      let deduplicated: Bool
      let enqueued: Int
    }
    let ack = try JSONDecoder().decode(
      Acknowledgement.self, from: Data(snapshot.tail.utf8))
    guard ack.accepted,
      ack.project_id == notice.projectID,
      ack.task_id == notice.taskID,
      ack.eventId == Self.eventID(projectID: notice.projectID, taskID: notice.taskID),
      ack.enqueued >= 0
    else {
      throw PipeError.invalidAcknowledgement
    }
    return true
  }

  private static func eventID(projectID: String, taskID: String) -> String {
    let canonical =
      "{\"name\":\"task.completed\",\"project_id\":\"\(projectID)\",\"task_id\":\"\(taskID)\"}"
    let digest = SHA256.hash(data: Data(canonical.utf8))
    let hex = digest.map { String(format: "%02x", Int($0)) }.joined()
    return "evt_" + String(hex.prefix(32))
  }
}

enum PipeError: Error {
  case invalidConfiguration
  case invalidRecord
  case childFailed
  case invalidAcknowledgement
}
