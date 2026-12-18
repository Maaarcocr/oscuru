import SwiftUI
import OscuruFlow

/// The work of others that ships inside Oscuru, with the licence that asks to be shown with it:
/// the depth model (`scripts/fetch-models.sh`), under the Apache License 2.0, whose text is
/// `Apache-2.0.txt` in the app's resources; and the DNG SDK, whose way of reading and applying
/// creative profiles Oscuru follows, with the notice its licence asks for; and Meta's SAM 3.1, the
/// model for masks, under the SAM License, whose text is `SAM-License.txt` and must ship with it.
struct AcknowledgementsView: View {
    private let licence = Self.text("Apache-2.0")
    private let samLicence = Self.text("SAM-License")

    private static func text(_ name: String) -> String? {
        Bundle.main.url(forResource: name, withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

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
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "DNG SDK").font(.headline)
                    Text(verbatim: "Copyright 2006-2023 Adobe Systems Incorporated. All Rights Reserved.")
                        .font(.subheadline)
                    Text(verbatim: "This product includes DNG technology under license by Adobe Systems Incorporated.")
                        .font(.footnote)
                    Text(.acknowledgementsDng)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "SAM 3.1").font(.headline)
                    Text(verbatim: "Meta Platforms, Inc.")
                        .font(.subheadline)
                    Text(.acknowledgementsMasksModel)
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
            if let samLicence {
                Section {
                    Text(verbatim: samLicence)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text(verbatim: "SAM License")
                }
            }
        }
        .navigationTitle(.acknowledgementsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("acknowledgements")
    }
}
