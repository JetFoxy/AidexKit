@testable import AidexKit
import XCTest

/// Trio rebuilds the CGM manager from `rawState` on every launch, the same as it does the
/// pump manager. `ApexPumpManagerRestoreTests` exists because that path connected nothing
/// for the pump: `connectToPump()` had no caller on it, so a relaunched pump answered every
/// command "not connected" until somebody opened its settings screen.
///
/// The CGM manager never had a separate "connect" entry point to forget to call in the
/// first place — `SensorTransport` reconnects on its own from `centralManagerDidUpdateState`
/// once Bluetooth is ready, gated on `targetSerial`, and a drop is picked back up by
/// `didDisconnectPeripheral` scheduling a backoff retry, gated the same way. Both of those
/// only work if the restored manager actually hands the transport a serial and a peripheral
/// identifier to reconnect to, which is what these tests pin: the precondition the pump was
/// missing is present here by construction.
final class SensorCGMManagerRestoreTests: XCTestCase {
    private func rawState(serial: String?, peripheralID: UUID?) -> [String: Any] {
        SensorCGMManagerState(sensorSerial: serial, pairedPeripheralID: peripheralID).rawValue
    }

    func testRestoringAPairedSensorHandsTheTransportItsTargetAndIdentifier() throws {
        let identifier = UUID()
        let manager = try XCTUnwrap(
            AiDexCGMManager(rawState: rawState(serial: "AIDEXTEST01", peripheralID: identifier))
        )

        // Without these two, `reconnectToPairedSensor()` falls back to `startScanning()`,
        // which cannot find a sensor iOS is already holding connected from before the
        // relaunch — the same trap the pump's stored identifier fell into when nothing
        // wrote it.
        XCTAssertEqual(manager.transport.targetSerial, "AIDEXTEST01")
        XCTAssertEqual(manager.transport.pairedPeripheralID, identifier)
    }

    func testRestoringAnUnpairedManagerHasNothingToReconnectTo() throws {
        // Mid-onboarding there is no serial to reconnect to yet; `pair(with:serial:)` is
        // what gives the transport one once there is.
        let manager = try XCTUnwrap(AiDexCGMManager(rawState: rawState(serial: nil, peripheralID: nil)))

        XCTAssertNil(manager.transport.targetSerial)
        XCTAssertNil(manager.transport.pairedPeripheralID)
        XCTAssertFalse(manager.isOnboarded)
    }
}
