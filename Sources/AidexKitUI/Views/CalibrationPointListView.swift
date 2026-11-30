import AidexKit
import SwiftUI

/// Every calibration point for the current sensor, newest first.
struct CalibrationPointListView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel

    var body: some View {
        List {
            if viewModel.calibrationPoints.isEmpty {
                ContentUnavailableView(
                    "No calibration points",
                    systemImage: "target",
                    description: Text("Add a finger-stick reference to improve sensor accuracy.")
                )
            } else {
                Section {
                    ForEach(viewModel.calibrationPoints) { point in
                        row(for: point)
                    }
                    .onDelete { indexSet in
                        indexSet.map { viewModel.calibrationPoints[$0] }.forEach(viewModel.removePoint)
                    }
                } footer: {
                    Text(footer)
                }
            }
        }
        .navigationTitle("Calibration points")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var footer: String {
        switch viewModel.calibrationKind {
        case .hardware:
            return "This sensor calibrates itself, so these points are a record only. Disabling one changes nothing."
        default:
            return "Disabling a point keeps the record but drops it from the correction."
        }
    }

    private func row(for point: CalibrationPoint) -> some View {
        let unit = viewModel.displayGlucoseUnitLabel
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Ref \(viewModel.displayString(fromMgDl: Double(point.referenceGlucoseMgDl)))")
                        .font(.headline)
                    Text("→").foregroundStyle(.secondary)
                    Text("Sensor \(viewModel.displayString(fromMgDl: Double(point.sensorValueAtTime)))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(point.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                HStack(spacing: 4) {
                    Text("Offset").font(.caption2).foregroundStyle(.secondary)
                    Text(offsetText(point))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(offsetColor(point))
                    Text(unit).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { point.isEnabled },
                set: { _ in viewModel.togglePoint(point) }
            ))
                .labelsHidden()
                .tint(.green)
        }
        .opacity(point.isEnabled ? 1 : 0.5)
    }

    private func offsetText(_ point: CalibrationPoint) -> String {
        let shown = viewModel.displayString(fromMgDl: Double(abs(point.offsetMgDl)))
        return (point.offsetMgDl >= 0 ? "+" : "−") + shown
    }

    private func offsetColor(_ point: CalibrationPoint) -> Color {
        point.offsetMgDl > 0 ? .orange : point.offsetMgDl < 0 ? .blue : .secondary
    }
}
