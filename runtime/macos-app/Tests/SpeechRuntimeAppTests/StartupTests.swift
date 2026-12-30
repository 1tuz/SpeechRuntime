import Foundation
import RuntimeUIModel
import XCTest
@testable import SpeechRuntimeApp

@MainActor
final class StartupTests: XCTestCase {
    private func ready(loaded: Bool = false) throws -> RuntimeSnapshot {
        let json = """
        {"ok":true,"default_model":"tinyasr-en-ru-uk","worker":{"pid":42,
        "models":[{"model":"tinyasr-en-ru-uk","loaded":\(loaded)}]}}
        """
        return try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(json.utf8))
    }

    func testReadyTransitionLoadsOnceWithoutKeepWarm() async throws {
        let token = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: token) }
        try Data("test".utf8).write(to: token)
        let load = expectation(description: "one initial load")
        load.assertForOverFulfill = true
        let api = RuntimeAPI(endpoint: RuntimeAPI.endpoint, tokenURL: token) { request in
            XCTAssertEqual(request.url?.path, "/v1/models/load")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
            XCTAssertEqual(body?["model"], TinyASRSpec.id)
            load.fulfill()
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let previous = UserDefaults.standard.object(forKey: "keepModelWarm")
        UserDefaults.standard.set(false, forKey: "keepModelWarm")
        defer { UserDefaults.standard.set(previous, forKey: "keepModelWarm") }
        let model = AppModel(api: api)
        XCTAssertFalse(model.keepModelWarm)
        model.beginStartup()
        XCTAssertTrue(model.busy)
        model.completeStartup(try ready())
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.prewarming)
        XCTAssertTrue(model.running)
        await fulfillment(of: [load], timeout: 2)
    }

    func testReadyTransitionSkipsAlreadyLoadedModel() throws {
        let model = AppModel(api: RuntimeAPI { _ in
            XCTFail("unexpected load")
            throw CancellationError()
        })
        model.beginStartup()
        model.completeStartup(try ready(loaded: true))
        XCTAssertFalse(model.prewarming)
    }

    func testOldSecondaryHelperIsUpgradedBeforeRegistration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("helper-policy")
        try Data("legacy".utf8).write(to: marker)
        XCTAssertFalse(TinyAsrModelStore.helperIsCurrent(in: directory))
        let action = try await TinyAsrModelStore.prepareForLaunch(
            selected: GigaamModelSpec.id, configuredPath: AppPaths.tinyASRModel.path, installed: true
        ) {
            try Data("ru-en-v1\n".utf8).write(to: marker)
        }
        XCTAssertEqual(action, .register)
        XCTAssertTrue(TinyAsrModelStore.helperIsCurrent(in: directory))
    }

    func testOfflineSecondaryHelperIsHiddenAndRetried() async throws {
        let action = try await TinyAsrModelStore.prepareForLaunch(
            selected: GigaamModelSpec.id, configuredPath: AppPaths.tinyASRModel.path, installed: true
        ) { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(action, .unregister)
        let retry = try await TinyAsrModelStore.prepareForLaunch(
            selected: GigaamModelSpec.id, configuredPath: nil, installed: true
        ) {}
        XCTAssertEqual(retry, .register)
    }

    func testFailedSelectedHelperStopsLaunchAndCancellationIsPropagated() async throws {
        do {
            _ = try await TinyAsrModelStore.prepareForLaunch(
                selected: TinyASRSpec.id, configuredPath: AppPaths.tinyASRModel.path, installed: true
            ) { throw URLError(.notConnectedToInternet) }
            XCTFail("must not start with the wrong helper")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        do {
            _ = try await TinyAsrModelStore.prepareForLaunch(
                selected: GigaamModelSpec.id, configuredPath: AppPaths.tinyASRModel.path, installed: true
            ) { throw CancellationError() }
            XCTFail("must propagate cancellation")
        } catch is CancellationError {}
    }

    func testIncompleteManagedInstallCannotBeAdvertised() async throws {
        let action = try await TinyAsrModelStore.prepareForLaunch(
            selected: GigaamModelSpec.id, configuredPath: AppPaths.tinyASRModel.path, installed: false
        ) { XCTFail("incomplete install cannot be upgraded") }
        XCTAssertEqual(action, .unregister)
    }

    func testAbsentOrCustomSecondaryModelDoesNotDownload() async throws {
        for (path, installed) in [(nil as String?, false), ("/custom/model.tzf", true)] {
            let action = try await TinyAsrModelStore.prepareForLaunch(
                selected: GigaamModelSpec.id, configuredPath: path, installed: installed
            ) { XCTFail("unexpected update") }
            XCTAssertEqual(action, .unchanged)
        }
    }
}
