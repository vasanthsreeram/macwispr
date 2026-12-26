import XCTest
@testable import MacWisprCore

final class ModelCatalogTests: XCTestCase {
    func testCohereIsOfferedAndDefaultFromMacOS15() {
        XCTAssertEqual(ModelCatalog.available(macOSMajor: 15), ["Cohere-Nano", "Parakeet-Redux"])
        XCTAssertEqual(ModelCatalog.defaultModelID(macOSMajor: 26), "Cohere-Nano")
    }

    func testMacOS14OnlyGetsRedux() {
        XCTAssertEqual(ModelCatalog.available(macOSMajor: 14), ["Parakeet-Redux"])
        // e.g. preferences copied from a newer Mac
        XCTAssertEqual(ModelCatalog.migrate(savedModelID: "Cohere-Nano", macOSMajor: 14), "Parakeet-Redux")
    }

    func testUpdatingKeepsRedux() {
        XCTAssertEqual(ModelCatalog.migrate(savedModelID: "Parakeet-Redux", macOSMajor: 26), "Parakeet-Redux")
    }

    func testRetiredSelectionsGetTheDefault() {
        // Raw values saved by earlier builds (Qwen 0.6B / 1.7B, Parakeet v3 INT4 / INT8).
        for legacy in ["0.6B", "1.7B", "Parakeet-INT4", "Parakeet-INT8", "garbage", ""] {
            XCTAssertEqual(ModelCatalog.migrate(savedModelID: legacy, macOSMajor: 15), "Cohere-Nano", legacy)
            XCTAssertEqual(ModelCatalog.migrate(savedModelID: legacy, macOSMajor: 14), "Parakeet-Redux", legacy)
        }
        XCTAssertEqual(ModelCatalog.migrate(savedModelID: nil, macOSMajor: 15), "Cohere-Nano")
    }

    func testSidebarPanes() {
        XCTAssertEqual(
            MainPane.allCases.map(\.title),
            ["Home", "Appearance", "Configuration", "Sound", "History", "Meetings", "About"]
        )
        XCTAssertEqual(MainPane.sidebarSections.flatMap { $0 }, MainPane.allCases)
        XCTAssertEqual(MainPane.settings, .configuration)
    }
}

final class PhotonSetupPlanTests: XCTestCase {
    let root = URL(fileURLWithPath: "/tmp/mw-photon-root")

    func testPrefersBundledUVWithManagedPython() throws {
        let plan = try XCTUnwrap(PhotonSetupPlan.make(
            root: root, uvPath: "/App/Contents/Helpers/uv", pythonPath: "/opt/homebrew/bin/python3"))
        XCTAssertEqual(plan.method, .uv)
        XCTAssertEqual(plan.steps.count, 2)
        let venv = plan.steps[0]
        XCTAssertEqual(venv.executable, "/App/Contents/Helpers/uv")
        XCTAssertTrue(venv.arguments.contains("--managed-python"))
        XCTAssertEqual(venv.arguments.last, "/tmp/mw-photon-root/venv")
        let install = plan.steps[1]
        XCTAssertEqual(Array(install.arguments.prefix(2)), ["pip", "install"])
        XCTAssertTrue(install.arguments.contains("moondream==2.6.1"))
        XCTAssertTrue(PhotonSetupPlan.packages.allSatisfy { $0.contains("==") }, "every package is pinned exactly")
        XCTAssertTrue(install.arguments.contains("tokenizers==0.23.3"))
        XCTAssertEqual(install.environment["UV_PYTHON_INSTALL_DIR"], "/tmp/mw-photon-root/python")
        XCTAssertEqual(install.environment["UV_CACHE_DIR"], "/tmp/mw-photon-root/uv-cache")
        XCTAssertEqual(plan.venvPython.path, "/tmp/mw-photon-root/venv/bin/python")
    }

    func testOlderRuntimeIsKeptOnlyWhenItWorks() {
        func site(torch: String, tokenizers: String) -> [String] {
            ["moondream-2.6.1.dist-info", "kestrel-0.9.1.dist-info",
             "torch-\(torch).dist-info", "tokenizers-\(tokenizers).dist-info", "torch_c_dlpack_ext-0.1.5.dist-info"]
        }
        XCTAssertTrue(PhotonSetupPlan.isCompatible(sitePackages: site(torch: "2.14.1", tokenizers: "0.23.3")))
        XCTAssertFalse(PhotonSetupPlan.isCompatible(sitePackages: site(torch: "2.15.0", tokenizers: "0.23.3")))
        XCTAssertFalse(PhotonSetupPlan.isCompatible(sitePackages: site(torch: "2.14.1", tokenizers: "1.0.1")))
        XCTAssertFalse(PhotonSetupPlan.isCompatible(sitePackages: []))
    }

    func testFallsBackToPipWithoutUV() throws {
        let plan = try XCTUnwrap(PhotonSetupPlan.make(root: root, uvPath: nil, pythonPath: "/usr/local/bin/python3"))
        XCTAssertEqual(plan.method, .pip)
        XCTAssertEqual(plan.steps[0].arguments, ["-m", "venv", "/tmp/mw-photon-root/venv"])
        XCTAssertEqual(plan.steps[1].executable, "/tmp/mw-photon-root/venv/bin/python")
    }

    func testNoRuntimeWithoutUVOrPython() {
        XCTAssertNil(PhotonSetupPlan.make(root: root, uvPath: nil, pythonPath: nil))
    }

    func testServerGoesOfflineOnlyOnceWeightsExist() {
        XCTAssertNil(PhotonSetupPlan.serverEnvironment(weightsReady: false)["HF_HUB_OFFLINE"])
        XCTAssertEqual(PhotonSetupPlan.serverEnvironment(weightsReady: true)["HF_HUB_OFFLINE"], "1")
    }
}

final class InsertionDecisionTests: XCTestCase {
    func testPastesWhenAllowed() {
        XCTAssertEqual(InsertionDecision.decide(mode: .paste, canPostEvents: true, secureInputActive: false), .copyAndPaste)
        XCTAssertEqual(InsertionDecision.decide(mode: .typeOut, canPostEvents: true, secureInputActive: false), .typeOut)
    }

    func testWithoutAccessibilityOnlyCopies() {
        XCTAssertEqual(
            InsertionDecision.decide(mode: .paste, canPostEvents: false, secureInputActive: false),
            .copyOnly(reason: InsertionDecision.needsAccessibility))
    }

    func testSecureInputBlocksSyntheticPaste() {
        XCTAssertEqual(
            InsertionDecision.decide(mode: .paste, canPostEvents: true, secureInputActive: true),
            .copyOnly(reason: InsertionDecision.secureInput))
    }

    func testAccessibilityResetTargetsOnlyThisApp() {
        XCTAssertEqual(
            AccessibilityRepair.resetArguments(bundleID: "com.vasanthsreeram.macwispr"),
            ["reset", "Accessibility", "com.vasanthsreeram.macwispr"])
    }
}
