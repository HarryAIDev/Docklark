import Foundation
import XCTest
@testable import SessionCore

final class DockerComposeTests: XCTestCase {
    func testInventoryParsesLegacyQuotedMetadataAndOptionalPaths() throws {
        let id = String(repeating: "a", count: 64)
        let data = Data(("DOCKLARK_COMPOSE\tstandalone\ndaemon\tready\n" +
            "service\t\"\(id)\"\t\"/demo_web_1\"\t\"busybox:1\"\t\"demo\"\t\"web\"\t\"/srv/a \\\"quoted\\\"\"\t\"/srv/a \\\"quoted\\\"/compose.yml\"\trunning\t0\n").utf8)
        let inventory = try ComposeInventory.parse(data)
        XCTAssertEqual(inventory.cli, .standalone); XCTAssertTrue(inventory.daemonAvailable)
        XCTAssertEqual(inventory.services.first?.container, "demo_web_1")
        XCTAssertEqual(inventory.discoveredProject("demo")?.directory, "/srv/a \"quoted\"")
        XCTAssertEqual(try ComposeInventory.parse(Data("DOCKLARK_COMPOSE\tdocker_missing\n".utf8)).cli, .dockerMissing)
        XCTAssertThrowsError(try ComposeInventory.parse(Data("unframed data".utf8)))
    }
    func testPluginAndStandaloneCommandsQuoteAllPathsAndNeverPruneVolumes() throws {
        let project = ComposeProject(name: "test-project", directory: "/srv/o'ne $HOME", files: ["/srv/a.yml", "/srv/another $(touch bad).yml"])
        for cli in [ComposeCLI.plugin, .standalone] {
            for action in ComposeAction.allCases {
                let command = try DockerComposeCommand.run(action, project: project, cli: cli, service: "web.service")
                XCTAssertTrue(command.contains(cli.command + " -p 'test-project'"))
                XCTAssertTrue(command.contains("-f '/srv/another $(touch bad).yml'"))
                XCTAssertFalse(command.contains("--volumes")); XCTAssertFalse(command.contains("--remove-orphans"))
                if action == .down { XCTAssertTrue(command.hasSuffix(" down 2>&1")) }
            }
        }
        for name in ["-p", "a;rm", "CAPS", "$(true)"] {
            XCTAssertThrowsError(try ComposeProject(name: name, directory: "/tmp", files: ["/tmp/c.yml"]).validate())
        }
        XCTAssertThrowsError(try DockerComposeCommand.run(.up, project: project, cli: .plugin, service: "--scale"))
        XCTAssertThrowsError(try DockerComposeCommand.run(.up, project: project, cli: .missing))
    }
    func testMultipleConfigLabelsRequireAnExplicitProjectDefinition() throws {
        let id = String(repeating: "b", count: 64)
        let row = "service\t\"\(id)\"\t\"/app\"\t\"busybox\"\t\"demo\"\t\"web\"\t\"/srv\"\t\"/srv/a.yml,/srv/b.yml\"\texited\t1\n"
        let inventory = try ComposeInventory.parse(Data(("DOCKLARK_COMPOSE\tplugin\ndaemon\tready\n" + row).utf8))
        XCTAssertEqual(inventory.names, ["demo"]); XCTAssertNil(inventory.discoveredProject("demo"))
    }
}

extension DockerComposeTests {
    func testLegacyProjectNamesTrackComposeNormalizationBefore121() throws {
        for (version, expected) in [("1.17.1", "myproject123"), ("1.20.0", "myproject123"), ("1.21.0", "my_project-123"), ("1.29.2", "my_project-123")] {
            let text = "DOCKLARK_COMPOSE\tstandalone\nDOCKLARK_COMPOSE_VERSION\t" + version + "\ndaemon\tready\n"
            let inventory = try ComposeInventory.parse(Data(text.utf8))
            XCTAssertEqual(inventory.actualProjectName("my_project-123"), expected)
        }
    }
}
