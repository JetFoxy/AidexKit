import AidexKit
import SwiftUI

/// Record a finger-stick with the sensor value and time the user chooses.
struct CalibrationPointEntryView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var referenceText = ""
    @State private var sensorText = ""
    @State private var date = Date()

    private var reference: Double? { viewModel.parseDisplayValue(referenceText) }
    private var sensorValue: Double? { viewModel.parseDisplayValue(sensorText) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(explanation)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Finger-stick reference") {
                    field("Blood glucose", text: $referenceText)
                }

                Section("Sensor reading at that time") {
                    field("Sensor value", text: $sensorText)
                    if let current = viewModel.currentSensorDisplayText {
                        Button {
                            sensorText = current
                        } label: {
                            Label(
                                "Use current: \(current) \(viewModel.displayGlucoseUnitLabel)",
                                systemImage: "arrow.turn.down.left"
                            )
                        }
                    }
                }

                Section("Time") {
                    DatePicker(
                        "Taken at",
                        selection: $date,
                        in: ...Date(),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                }

                if let error = viewModel.errorMessage {
                    Section { Text(error).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Add calibration point")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(reference == nil || sensorValue == nil)
                }
            }
            .onAppear {
                viewModel.errorMessage = nil
                if sensorText.isEmpty, let current = viewModel.currentSensorDisplayText {
                    sensorText = current
                }
            }
        }
    }

    private var explanation: String {
        switch viewModel.calibrationKind {
        case .hardware:
            return "Nothing is sent to the sensor. The point is stored in the history only."
        default:
            return "The point is added to the correction. Nothing is sent to the sensor."
        }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        HStack {
            TextField(title, text: text)
                .keyboardType(.decimalPad)
                .font(.system(.title2, design: .monospaced))
            Text(viewModel.displayGlucoseUnitLabel).foregroundStyle(.secondary)
        }
    }

    private func save() {
        guard let reference, let sensorValue else { return }
        if viewModel.addManualPoint(referenceDisplay: reference, sensorDisplay: sensorValue, at: date) {
            dismiss()
        }
    }
}
