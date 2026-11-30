import AidexKit
import SwiftUI

/// First screen of onboarding: find the AiDex sensor and pair with it.
struct SensorPairingView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel
    let didPair: () -> Void
    let didCancel: () -> Void

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pair \(viewModel.sensorType.displayName)")
                        .font(.headline)
                    Text(
                        "Keep your phone near the sensor and pick it from the list below. "
                            + "Warm-up takes about \(viewModel.sensorType.warmupMinutes) minutes."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section("Nearby sensors") {
                if viewModel.discovered.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Searching…").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(viewModel.discovered) { device in
                        Button {
                            viewModel.pair(with: device)
                            didPair()
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.name)
                                    Text("Signal \(device.rssi) dBm")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }

            if let error = viewModel.errorMessage {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Add CGM")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: didCancel)
            }
        }
        .onAppear { viewModel.startScanning() }
        .onDisappear { viewModel.stopScanning() }
    }
}
