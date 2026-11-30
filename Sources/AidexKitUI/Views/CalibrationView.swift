import AidexKit
import SwiftUI

/// Enter a finger-stick and manage the points it produces.
struct CalibrationView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel
    @State private var entry: String = ""
    @State private var isAddingPoint = false
    @FocusState private var entryFocused: Bool

    var body: some View {
        List {
            explanationSection
            entrySection

            if let fit = viewModel.currentFit {
                Section("Current correction") {
                    LabeledContent("Slope", value: String(format: "%.3f", fit.slope))
                    LabeledContent(
                        "Offset",
                        value: "\(viewModel.displayString(fromMgDl: Double(fit.intercept))) \(viewModel.displayGlucoseUnitLabel)"
                    )
                }
            }

            if viewModel.calibrationKind == .software {
                Section("Algorithm") {
                    Picker("Algorithm", selection: $viewModel.calibrationAlgorithm) {
                        ForEach(CalibrationAlgorithm.allCases, id: \.self) { algorithm in
                            Text(algorithm.displayName).tag(algorithm)
                        }
                    }
                    Text("Adaptive Ensemble blends the other four and is the default.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            pointsSection
        }
        .navigationTitle("Calibration")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isAddingPoint) {
            CalibrationPointEntryView(viewModel: viewModel)
        }
    }

    private var explanationSection: some View {
        Section {
            Text(explanation)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var explanation: String {
        switch viewModel.calibrationKind {
        case .hardware:
            return """
            This sensor calibrates itself. The value you enter is sent to the sensor, \
            which adjusts its own readings — the app does not correct them further.
            """
        case .software:
            return """
            The app corrects this sensor's readings from the finger-stick values you \
            enter. Two or more points let it fit a slope; one point shifts readings by \
            a fixed amount.
            """
        case .none:
            return "This sensor does not support calibration."
        }
    }

    @ViewBuilder private var entrySection: some View {
        Section("Blood glucose") {
            if let warning = viewModel.calibrationConditionMessage {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            HStack {
                TextField(viewModel.displayGlucoseUnitLabel, text: $entry)
                    .keyboardType(.decimalPad)
                    .focused($entryFocused)
                Button("Calibrate", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.parseDisplayValue(entry) == nil)
            }

            if let error = viewModel.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            if let success = viewModel.successMessage {
                Text(success).font(.footnote).foregroundStyle(.green)
            }
        }
    }

    @ViewBuilder private var pointsSection: some View {
        Section("Calibration points") {
            NavigationLink {
                CalibrationPointListView(viewModel: viewModel)
            } label: {
                LabeledContent("History", value: "\(viewModel.calibrationPoints.count)")
            }
            Button("Add point manually…") { isAddingPoint = true }
        }
    }

    private func submit() {
        guard let value = viewModel.parseDisplayValue(entry) else { return }
        entryFocused = false
        viewModel.submitCalibration(mgDl: viewModel.mgDl(fromDisplay: value))
        entry = ""
    }
}
