import GRDB

extension ServiceStoreSchema {
  /// Completion notifications: an explicitly authorized project scope and a durable outbox
  /// that captures completed DeepSeek Harness (Desktop) task events in the same transaction
  /// that records the task.completed event. Rows are only created for scoped projects; an
  /// empty scope disables capture without touching the existing event stream.
  static func createVersionThirtyOne(in db: Database) throws {
    try db.execute(
      sql: """
        CREATE TABLE bridge_service_notification_scopes (
          project_id TEXT PRIMARY KEY NOT NULL
            REFERENCES bridge_service_projects(project_id) ON DELETE CASCADE
        );

        CREATE TABLE bridge_service_notification_outbox (
          event_id INTEGER PRIMARY KEY NOT NULL,
          project_id TEXT NOT NULL
            REFERENCES bridge_service_projects(project_id) ON DELETE CASCADE,
          task_id TEXT NOT NULL,
          provider_id TEXT NOT NULL,
          provider_session_id TEXT,
          completed_at REAL NOT NULL,
          UNIQUE(project_id, task_id),
          CHECK(length(CAST(task_id AS BLOB)) BETWEEN 1 AND 128),
          CHECK(length(CAST(provider_id AS BLOB)) BETWEEN 1 AND 64),
          CHECK(provider_session_id IS NULL OR
            length(CAST(provider_session_id AS BLOB)) BETWEEN 1 AND 1024)
        );

        CREATE TRIGGER bridge_service_notification_on_completion
        AFTER INSERT ON bridge_service_task_events
        WHEN NEW.kind = 'task.completed'
        BEGIN
          INSERT OR IGNORE INTO bridge_service_notification_outbox (
            event_id, project_id, task_id, provider_id, provider_session_id, completed_at
          )
          SELECT NEW.event_id, t.project_id, t.task_id, t.provider_id,
                 t.provider_session_id, NEW.created_at
          FROM bridge_service_tasks t
          JOIN bridge_service_notification_scopes s ON s.project_id = t.project_id
          WHERE t.task_id = NEW.task_id
            AND t.status = 'completed'
            AND t.provider_id = 'deepseek-harness-desktop'
            AND t.task_id LIKE 'tsk-%';
        END;

        UPDATE bridge_service_meta SET schema_version = 31 WHERE singleton = 1;
        """)
  }
}
