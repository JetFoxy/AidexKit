import Foundation
import LoopKit

/// AiDex / LinX.
///
/// Calibrates in hardware: a finger-stick is written to the sensor with
/// `SET_CALIBRATION (0x25)` and the sensor recalibrates itself, so no software
/// correction is layered on top.
public final class AiDexCGMManager: SensorCGMManager {
    override public class var sensorType: SensorType { .aidex }

    override public class var pluginIdentifier: String { "AiDexCGMManager" }

    override public func makeDriver(store: SensorStateStore) -> SensorDriver {
        let driver = AiDexSensorManager()
        driver.stateStore = store
        return driver
    }
}
