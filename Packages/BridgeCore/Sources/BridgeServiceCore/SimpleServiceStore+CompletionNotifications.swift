import Foundation
import GRDB

/// Completion notice for the private notification adapter. The JSON member names and value
/// formats are the adapter's contract (`notification_dev.normalized_event`).
public struct BridgeCompletionNotice: Codable, Equatable, Sendable {
  public let kind: String
  public let projectID: String
  public let taskID: String
  public let providerID: String
  public let status: String
  public let completedAt: String

  enum CodingKeys: String, CodingKey {
    case kind
    case projectID = "project_id"
    case taskID = "task_id"
    case providerID = "provider_id"
    case status
    case completedAt = "completed_at"
  }

  public init(
    kind: String = "task.completed",
    projectID: String,
    taskID: String,
    providerID: String = "deepseek-harness-desktop",
    status: String = "completed",
    completedAt: String
  ) {
    self.kind = kind
    self.projectID = projectID
    self.taskID = taskID
    self.providerID = providerID
    self.status = status
    self.completedAt = completedAt
  }
}

extension SimpleServiceStore {
  private static let notificationIdentifierPattern = "^[A-Za-z0-9_-]{1,128}$"

  /// Replaces the completion notification scope. Projects must exist and allow reads; an
  /// empty input would disable capture, so callers must pass at least one project or not call.
  public func configureCompletionNotifications(projectIDs: [String]) throws {
    guard !projectIDs.isEmpty, projectIDs.count <= 50,
      Set(projectIDs).count == projectIDs.count,
      projectIDs.allSatisfy({
        !$0.isEmpty && $0.range(of: Self.notificationIdentifierPattern, options: .regularExpression)
          != nil
      })
    else {
      throw ServiceStoreError.invalidArgument("notification.projectScope")
    }
    do {
      try database.write { db in
        for projectID in projectIDs {
          let permission = try String.fetchOne(
            db,
            sql: """
              SELECT read_permission FROM bridge_service_projects WHERE project_id = ?
              """,
            arguments: [projectID]
          )
          guard permission == "allowed" else {
            throw ServiceStoreError.invalidArgument("notification.projectScope")
          }
        }
        try db.execute(sql: "DELETE FROM bridge_service_notification_scopes")
        for projectID in projectIDs {
          try db.execute(
            sql: "INSERT INTO bridge_service_notification_scopes (project_id) VALUES (?)",
            arguments: [projectID]
          )
        }
        try db.execute(
          sql: """
            DELETE FROM bridge_service_notification_outbox
            WHERE project_id NOT IN (
              SELECT project_id FROM bridge_service_notification_scopes
            )
            """)
      }
    } catch let error as ServiceStoreError {
      throw error
    } catch {
      throw ServiceStoreError.storageFailure
    }
  }

  /// Delivers the head outbox row one at a time and removes it only after `deliver` returns
  /// true. The receiver commits its deduplicated copy first, so a lost acknowledgement only
  /// causes a redelivery that the receiver discards.
  public func runCompletionNotifications(
    deliver: @escaping @Sendable (BridgeCompletionNotice) async throws -> Bool
  ) async {
    var retryDelay: TimeInterval = 1
    while !Task.isCancelled {
      do {
        guard let next = try nextCompletionNotification() else {
          retryDelay = 1
          try await Task.sleep(for: .milliseconds(500))
          continue
        }
        let accepted = try await deliver(next.notice)
        if accepted {
          try removeCompletionNotification(eventID: next.eventID)
          retryDelay = 1
        } else {
          try await Task.sleep(for: .milliseconds(Int64(retryDelay * 1000)))
          retryDelay = min(retryDelay * 2, 60)
        }
      } catch is CancellationError {
        return
      } catch {
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  private func nextCompletionNotification() throws -> (
    eventID: Int64, notice: BridgeCompletionNotice
  )? {
    let row = try database.read { db in
      try Row.fetchOne(
        db,
        sql: """
          SELECT o.event_id, o.project_id, o.task_id, o.provider_id,
                 o.provider_session_id, o.completed_at
          FROM bridge_service_notification_outbox o
          JOIN bridge_service_notification_scopes s ON s.project_id = o.project_id
          ORDER BY o.event_id
          LIMIT 1
          """)
    }
    guard let row else { return nil }
    let eventID: Int64 = row["event_id"]
    let projectID: String = row["project_id"]
    let taskID: String = row["task_id"]
    let providerID: String = row["provider_id"]
    let completedAt: Double = row["completed_at"]
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    let notice = BridgeCompletionNotice(
      projectID: projectID,
      taskID: taskID,
      providerID: providerID,
      completedAt: formatter.string(from: Date(timeIntervalSince1970: completedAt))
    )
    return (eventID: eventID, notice: notice)
  }

  private func removeCompletionNotification(eventID: Int64) throws {
    do {
      try database.write { db in
        try db.execute(
          sql: "DELETE FROM bridge_service_notification_outbox WHERE event_id = ?",
          arguments: [eventID]
        )
      }
    } catch {
      throw ServiceStoreError.storageFailure
    }
  }
}
