import SwiftUI
#if SWIFT_PACKAGE
import ReedCore
#endif

struct SettingsView: View {
    @Environment(Narrator.self) private var narrator
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    #endif
    @State private var showingSubstackSignIn = false

    private func voices<Tag: Hashable>(_ tag: @escaping (String) -> Tag) -> some View {
        ForEach(Narrator.Voice.Accent.allCases, id: \.self) { accent in
            Section(accent.rawValue) {
                ForEach(Narrator.Voice.all.filter { $0.accent == accent }) { voice in
                    Text(voice.name).tag(tag(voice.id))
                }
            }
        }
    }

    var body: some View {
        @Bindable var narrator = narrator
        Form {
            Section {
                Picker("Narrator", selection: $narrator.voice) {
                    voices { $0 }
                }
                Picker("Quotes", selection: $narrator.quoteVoice) {
                    Text("Same as narrator").tag(String?.none)
                    voices { Optional($0) }
                }
                HStack(spacing: 8) {
                    if narrator.previewVoice == nil {
                        Button("Play Sample", systemImage: "play.fill") { narrator.preview() }
                    } else {
                        Button("Stop Sample", systemImage: "stop.fill") { narrator.stopPreview() }
                        if !narrator.isPreviewPlaying {
                            ProgressView().controlSize(.small)
                            Text(narrator.voiceLoadingMessage ?? "Preparing sample…").monospacedDigit()
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = narrator.previewError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Reading Aloud")
            } footer: {
                Text("The first time you listen, Reed downloads about 120 MB. Each additional voice needs a small one-time download.")
            }
            Section {
                if SubstackAccount.shared.isSignedIn {
                    LabeledContent("Signed in") {
                        Button("Sign Out") { SubstackAccount.shared.signOut() }
                    }
                } else {
                    Button("Sign In to Substack…") { showingSubstackSignIn = true }
                }
            } header: {
                Text("Substack")
            } footer: {
                Text("Once you're signed in, the posts Substack picks for you appear under Discover.")
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingSubstackSignIn) { SubstackSignInView() }
        .onDisappear { narrator.stopPreview() }
        #if os(macOS)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        #else
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        #endif
    }
}
