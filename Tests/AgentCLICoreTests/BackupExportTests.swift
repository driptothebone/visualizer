#if os(macOS)
import Foundation
import XCTest
@testable import ClaudeVisualizerCore

final class BackupExportTests: XCTestCase {
    func testExportThroughSystemTempAlias() throws {
        let files = FileManager.default
        let temporary = VisualizerCLILocal.userTemporaryDirectory()
        let root = temporary.appendingPathComponent("backup-test-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }

        let physical = URL(fileURLWithPath: try XCTUnwrap(AppControlStaging.realPath(root)), isDirectory: true)
        let data = physical.appendingPathComponent("data", isDirectory: true)
        try files.createDirectory(at: data, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let writer = try UsageLedgerStore(path: data.appendingPathComponent("usage-ledger.db").path)
        try writer.registerInstallation(installationID: "local", machineID: "fixture-machine", createdAtMs: 0)
        try writer.writeMetadata(key: UsageLedgerStore.localInstallationKey, value: "local")
        writer.close()

        let name = UsageLedgerBackup.suggestedFilename()
        func export() throws -> BackupStagedResult {
            let folder = try AppControlStaging.makeExportFolder(in: root)
            XCTAssertTrue(AppControlStaging.isStagingFolder(folder, prefix: BackupStagedResult.stagingPrefix, stagingRoot: root))
            let expired = Date().addingTimeInterval(AppControlStaging.exportMaximumAge + 60)
            XCTAssertTrue(AppControlStaging.staleExportFolders(in: root, now: expired) == [folder])
            let file = folder.appendingPathComponent(name)
            try UsageLedgerBackup.download(from: data, to: file, machineLabel: "Fixture")
            return BackupStagedResult(stagedPath: file.path, fileName: name, sizeBytes: try Data(contentsOf: file).count)
        }

        let staged = try export()
        let saved = try VisualizerBackupTransfer.collect(staged, destination: nil, stagingRoot: root,
                                                         currentDirectory: physical).get()
        let destination = physical.appendingPathComponent(name)
        let bytes = try Data(contentsOf: destination)
        XCTAssertGreaterThan(bytes.count, 0)
        XCTAssertEqual(saved.sizeBytes, bytes.count)
        XCTAssertFalse(files.fileExists(atPath: URL(fileURLWithPath: staged.stagedPath).deletingLastPathComponent().path))

        let second = try export()
        XCTAssertThrowsError(try VisualizerBackupTransfer.collect(second, destination: nil, stagingRoot: root,
                                                                  currentDirectory: physical).get()) { error in
            XCTAssertEqual((error as? ControlFailure)?.code, "destination_exists")
        }
        XCTAssertEqual(try Data(contentsOf: destination), bytes)

        let link = root.appendingPathComponent("unexpected-link")
        try files.createSymbolicLink(at: link, withDestinationURL: physical)
        XCTAssertThrowsError(try AppControlStaging.makeExportFolder(in: link))
    }
}
#endif
