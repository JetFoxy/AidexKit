import AidexKit
import SwiftUI

/// Sensor status, with calibration one tap away.
struct SensorSettingsView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel
    let didFinish: () -> Void
    let deleteCGM: () -> Void

    @State private var showingDeleteConfirmation = false
    @State private var showingResetConfirmation = false
    @State private var showingUnpairConfirmation = false

    var body: some View {
        List {
            statusSection

            if viewModel.supportsManualCalibration {
                Section {
                    NavigationLink {
                        CalibrationView(viewModel: viewModel)
                    } label: {
                        HStack {
                            Text("Calibration")
                            Spacer()
                            Text(calibrationSummary)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Algorithm") {
                Picker("Glucose algorithm", selection: Binding(
                    get: { viewModel.manager.algorithmSelection },
                    set: { viewModel.manager.algorithmSelection = $0 }
                )) {
                    Text("Sensor (stock)").tag(AiDexAlgorithmSelection.stock)
                    Text("Adaptive V2").tag(AiDexAlgorithmSelection.adaptiveV2)
                    Text("Adaptive V2 + meter").tag(AiDexAlgorithmSelection.adaptiveV2Calibrated)
                }
                Text("Adaptive V2 estimates glucose from the sensor's raw signal instead of using the factory value directly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            deviceSection

            Section("Sensor actions") {
                Button("Reset sensor", role: .destructive) {
                    showingResetConfirmation = true
                }
                Button("Unpair sensor", role: .destructive) {
                    showingUnpairConfirmation = true
                }
            }

            Section {
                Button("Delete CGM", role: .destructive) {
                    showingDeleteConfirmation = true
                }
            }
        }
        .navigationTitle(viewModel.sensorType.displayName)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: didFinish)
            }
        }
        .onAppear { viewModel.refresh() }
        .confirmationDialog(
            "Delete this CGM?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete CGM", role: .destructive, action: deleteCGM)
        } message: {
            Text("Trio will stop receiving readings from this sensor. Its calibration history is deleted with it.")
        }
        .confirmationDialog(
            "Reset this sensor?",
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset sensor", role: .destructive) { viewModel.resetSensor() }
        } message: {
            Text("The sensor's stored history is cleared and it restarts its warm-up. The current session cannot be recovered.")
        }
        .confirmationDialog(
            "Unpair this sensor?",
            isPresented: $showingUnpairConfirmation,
            titleVisibility: .visible
        ) {
            Button("Unpair sensor", role: .destructive) { viewModel.unpairSensor() }
        } message: {
            Text(
                "The sensor clears its vendor bond. You may also need to forget it in the system Bluetooth settings before pairing again."
            )
        }
    }

    private var calibrationSummary: String {
        let count = viewModel.calibrationPoints.filter(\.isEnabled).count
        switch count {
        case 0: return "None"
        case 1: return "1 point"
        default: return "\(count) points"
        }
    }

    @ViewBuilder private var statusSection: some View {
        Section("Status") {
            LabeledContent("Connection", value: viewModel.snapshot?.connectionStatus ?? "unknown")

            if let info = viewModel.snapshot?.sensorInfo {
                LabeledContent("Sensor", value: info.serial)
                LabeledContent("Day", value: info.startDateVerified ? info.daysDisplay : "Unknown")

                if info.status == .warmingUp, let end = viewModel.warmupEndDate {
                    LabeledContent("Warm-up") {
                        Text(end, style: .relative)
                    }
                    Text("Readings appear once warm-up ends. Calibration is not accepted until then.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if info.status == .expired {
                    Label(
                        "This sensor has reached the end of its rated life.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }

                if info.startDateVerified {
                    ProgressView(value: Double(info.progress))
                        .tint(info.progress > 0.9 ? .orange : .accentColor)
                }

                if let lastReading = info.lastReading {
                    LabeledContent(
                        "Last reading",
                        value: lastReading.formatted(date: .omitted, time: .shortened)
                    )
                }
            } else {
                Text("No sensor paired.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var deviceSection: some View {
        if let snapshot = viewModel.snapshot {
            Section("Device") {
                if snapshot.batteryPercent >= 0 {
                    LabeledContent("Battery", value: "\(snapshot.batteryPercent)%")
                }
                if !snapshot.firmwareVersion.isEmpty {
                    LabeledContent("Firmware", value: snapshot.firmwareVersion)
                }
                if !snapshot.hardwareVersion.isEmpty {
                    LabeledContent("Hardware", value: snapshot.hardwareVersion)
                }
                if !snapshot.vendorModel.isEmpty {
                    LabeledContent("Model", value: snapshot.vendorModel)
                }
            }
        }
    }
}
