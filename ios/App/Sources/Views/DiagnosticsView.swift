import SwiftUI

/// What the app is doing right now, refreshed every second: the connection, the processor and
/// memory, each photo's assistant, what the engine is drawing or waiting for, the mask model's
/// speed test, and the latest events. Share sends all of it as a text file. For finding out why something is slow
/// or stuck.
struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @State private var shared: SharedFiles?
    @State private var problem: String?

    var body: some View {
        let diagnostics = Diagnostics.shared
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            List {
                lines(.diagnosticsNow, diagnostics.now(model: model), empty: nil)
                lines(.diagnosticsAssistants, diagnostics.assistants(model: model), empty: .diagnosticsNoPhotos)
                lines(.diagnosticsEngine, diagnostics.engine(model: model), empty: .diagnosticsEngineIdle)
                lines(.diagnosticsSlow, diagnostics.slow(model: model), empty: .diagnosticsNothingSlow)
                Section {
                    Text(.diagnosticsMasksTestAbout).font(.caption).foregroundStyle(.secondary)
                    Button(.diagnosticsRunMasksTestVision) { diagnostics.testMasks(.vision) }
                        .disabled(diagnostics.isTestingMasks)
                        .accessibilityIdentifier("diagnostics.masksTestVision")
                    Button(.diagnosticsRunMasksTest) { diagnostics.testMasks(.processor) }
                        .disabled(diagnostics.isTestingMasks)
                        .accessibilityIdentifier("diagnostics.masksTest")
                    Button(.diagnosticsRunMasksTestCoreML) { diagnostics.testMasks(.neuralEngine) }
                        .disabled(diagnostics.isTestingMasks)
                        .accessibilityIdentifier("diagnostics.masksTestCoreML")
                    Button(.diagnosticsRunMasksTestGraphics) { diagnostics.testMasks(.graphics) }
                        .disabled(diagnostics.isTestingMasks)
                        .accessibilityIdentifier("diagnostics.masksTestGraphics")
                    Button(.diagnosticsRunMasksTestOwnKernels) { diagnostics.testMasks(.ownKernels) }
                        .disabled(diagnostics.isTestingMasks)
                        .accessibilityIdentifier("diagnostics.masksTestOwnKernels")
                    ForEach(diagnostics.masksTestLines()) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.title).font(.subheadline.weight(.semibold))
                            Text(line.detail).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text(.diagnosticsMasksTest)
                }
                Section {
                    ForEach(diagnostics.events.suffix(80).reversed()) { event in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.date.formatted(date: .omitted, time: .standard))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(event.text).font(.caption)
                        }
                    }
                } header: {
                    Text(.diagnosticsLog)
                }
            }
        }
        .navigationTitle(.diagnosticsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    do {
                        shared = SharedFiles([try diagnostics.reportFile(model: model)])
                    } catch {
                        problem = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel(.diagnosticsShare)
                .accessibilityIdentifier("diagnostics.share")
            }
        }
        .sheet(item: $shared) { files in
            ShareSheet(urls: files.urls).presentationDetents([.medium, .large])
        }
        .alert(.shareFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button(.commonOk, role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func lines(_ title: LocalizedStringResource, _ lines: [Diagnostics.Line], empty: LocalizedStringResource?) -> some View {
        Section {
            if lines.isEmpty, let empty {
                Text(empty).foregroundStyle(.secondary)
            }
            ForEach(lines) { line in
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.title).font(.subheadline.weight(.semibold))
                    Text(line.detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(title)
        }
    }
}
