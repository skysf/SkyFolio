import SkyDocs
import SkyFolioTheme
import SwiftUI

/// iPhone、iPad 的「About」：版本、支持和隐私页面、第三方许可（设计第 7 条：分发时要带上）。
struct MobileAbout: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(String(localized: "Version"), value: Self.version)
                    Link(String(localized: "Support"), destination: URL(string: "https://skylu.ai/projects/skyfolio/support/")!)
                    Link(String(localized: "Privacy Policy"), destination: URL(string: "https://skylu.ai/projects/skyfolio/privacy/")!)
                } footer: {
                    Text(String(localized: "SkyFolio is open source under the AGPL-3.0 license."))
                }
                Section(String(localized: "Third-Party Licenses")) {
                    ForEach(ThirdPartyNotice.all) { notice in
                        NavigationLink {
                            ScrollView {
                                Text(verbatim: notice.license)
                                    .font(.footnote)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding()
                            }
                            .background(FolioTheme.paper.color)
                            .navigationTitle(notice.name)
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            LabeledContent(notice.name, value: notice.use)
                        }
                        .accessibilityIdentifier("license-\(notice.name)")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(FolioTheme.paper.color)
            .navigationTitle(String(localized: "About SkyFolio"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }.accessibilityIdentifier("about-done")
                }
            }
        }
        .tint(FolioTheme.accent.color)
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }
}
