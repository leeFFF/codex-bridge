import BridgeAgentCore
import Foundation

extension ServiceAgentRegistry {
  public func validateDesktopInstallation(installationID: AgentInstallationID) async throws
    -> ServiceAgentInstallationRecord
  {
    guard let record = try await store.agentInstallation(id: installationID),
      record.providerID == .deepSeekHarness || record.providerID == .deepSeekHarnessDesktop
    else {
      throw ServiceAgentRegistryError.installationUnavailable(installationID)
    }
    // Hashing every runtime artifact costs tens of seconds on large desktop
    // bundles. When all recorded files still carry the exact device, inode,
    // size, and modification time, reuse the stored digests instead.
    if desktopInstallationMetadataMatches(record) { return record }
    let identity = try captureIdentity(record.executablePath)
    guard identity.hasSameContent(as: record.executableIdentity),
      artifactsHaveSameContent(try captureArtifacts(record.artifacts, at: now()), record.artifacts),
      archivesHaveSameContent(
        try captureArchiveArtifacts(record.runtimeArtifacts), record.runtimeArtifacts)
    else { throw ServiceAgentRegistryError.installationNeedsReview(installationID) }
    return record
  }

  /// Stat-only comparison against a registered desktop installation. Returns
  /// false (forcing the full digest path) on any mismatch or read failure.
  private func desktopInstallationMetadataMatches(
    _ record: ServiceAgentInstallationRecord
  ) -> Bool {
    #if os(Windows)
      let executableIdentity = record.executableIdentity
      guard
        let executable = ServiceAgentArtifactInspection.metadata(
          executableIdentity.canonicalPath
        ),
        executable.device == executableIdentity.device,
        executable.inode == executableIdentity.inode,
        executable.size == executableIdentity.fileSize,
        executable.modificationTimeNanoseconds
          == executableIdentity.modificationTimeNanoseconds
      else { return false }
      for artifact in record.artifacts {
        let identity = artifact.identity
        guard let metadata = ServiceAgentArtifactInspection.metadata(identity.canonicalPath),
          metadata.device == identity.device,
          metadata.inode == identity.inode,
          metadata.size == identity.fileSize,
          metadata.modificationTimeNanoseconds == identity.modificationTimeNanoseconds
        else { return false }
      }
      for artifact in record.runtimeArtifacts {
        guard let metadata = ServiceAgentArtifactInspection.metadata(artifact.canonicalPath),
          metadata.device == artifact.device,
          metadata.inode == artifact.inode,
          metadata.size == artifact.fileSize,
          metadata.modificationTimeNanoseconds == artifact.modificationTimeNanoseconds
        else { return false }
      }
      return true
    #else
      return false
    #endif
  }

  public func validateForRuntimeBinding(
    installationID: AgentInstallationID,
    projectRoot: String? = nil, runtimeBinding: AgentRuntimeBinding?
  ) async throws
    -> ServiceAgentInstallationRecord
  {
    guard let runtimeBinding else {
      return try await validateForExecution(installationID: installationID)
    }
    let record = try await validateDesktopInstallation(installationID: installationID)
    guard
      record.providerID != .deepSeekHarnessDesktop
        || runtimeBinding.connectionMode == .nativeDesktop
    else { throw AgentRuntimeError.invalidRequest("dsh.desktop.runtimeBinding") }
    guard record.isEnabled else {
      throw ServiceAgentRegistryError.installationUnavailable(installationID)
    }
    let provider = try provider(for: record.providerID)
    let result = await provider.probe(
      try AgentProbeRequest(
        installation: record.agentInstallation(),
        projectRoot: projectRoot, runtimeBinding: runtimeBinding))
    guard result.available, result.installation.id == record.id,
      result.installation.providerID == record.providerID
    else {
      throw ServiceAgentRegistryError.connectionProbeFailed(installationID)
    }
    return try ServiceAgentInstallationRecord(
      id: record.id, providerID: record.providerID,
      displayName: record.displayName, executablePath: record.executablePath,
      executableIdentity: record.executableIdentity,
      version: result.installation.version ?? record.version,
      protocolRevision: result.installation.protocolRevision,
      adapterRevision: provider.descriptor.adapterRevision,
      trustProfile: record.trustProfile, securityProfileID: record.securityProfileID,
      isEnabled: record.isEnabled, availability: .available, capabilities: result.capabilities,
      artifacts: record.artifacts, runtimeArtifacts: record.runtimeArtifacts,
      lastProbeError: nil, lastProbedAt: record.lastProbedAt, createdAt: record.createdAt,
      updatedAt: record.updatedAt)
  }

  func selectedRuntimeBinding(for record: ServiceAgentInstallationRecord) async throws
    -> AgentRuntimeBinding?
  {
    guard record.providerID == .deepSeekHarness || record.providerID == .deepSeekHarnessDesktop
    else { return nil }
    let settings = ServiceSettings(store: store)
    return AgentRuntimeBinding(
      connectionMode: record.providerID == .deepSeekHarnessDesktop ? .nativeDesktop : .acp,
      profileID: record.providerID == .deepSeekHarnessDesktop
        ? try await settings.deepSeekHarnessDesktopTrust(installationID: record.id)?.profileID
        : nil,
      requestID: "catalog")
  }
}
