import SwiftUI

/// The work of others that ships inside Oscuru, with the licence that asks to be shown with it:
/// the depth model (`scripts/fetch-models.sh`), under the Apache License 2.0, whose text is
/// `Apache-2.0.txt` in the app's resources.
struct AcknowledgementsView: View {
    private let licence = Bundle.main.url(forResource: "Apache-2.0", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "Depth Anything V2 Small").font(.headline)
                    Text(verbatim: "Lihe Yang, Bingyi Kang, Zilong Huang, Zhen Zhao, Xiaogang Xu, Jiashi Feng, Hengshuang Zhao")
                        .font(.subheadline)
                    Text(.acknowledgementsDepth)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            if let licence {
                Section {
                    Text(verbatim: licence)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text(verbatim: "Apache License 2.0")
                }
            }
        }
        .navigationTitle(.acknowledgementsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("acknowledgements")
    }
}
