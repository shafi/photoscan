import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var usage: UsageStore
    @EnvironmentObject var people: PeopleStore
    @EnvironmentObject var history: ScanHistory
    @AppStorage("autoCapture") private var autoCapture = true
    @State private var confirmForget = false
    @Environment(\.dismiss) private var dismiss
    @State private var keyDraft = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(settings.apiKey == nil ? "sk-ant-…" : "Key saved. Paste to replace", text: $keyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if settings.apiKey != nil {
                        Button("Remove key", role: .destructive) { settings.apiKey = nil }
                    }
                    Picker("Model", selection: $settings.model) {
                        ForEach(AppSettings.models, id: \.0) { Text($0.1).tag($0.0) }
                    }
                } header: {
                    Text("Claude API")
                } footer: {
                    Text("Used to estimate each picture's date and location from its contents and to double-check orientation. Each picture is sent to Anthropic's API; create a key at platform.claude.com. The key is stored only in this iPhone's Keychain. Without a key, PhotoScan only reads printed date stamps.")
                }

                Section {
                    LabeledContent("This scan", value: "\(UsageStore.format(usage.session.cost)) · \(usage.session.calls) calls")
                    LabeledContent("All time", value: "\(UsageStore.format(usage.lifetime.cost)) · \(usage.lifetime.calls) calls")
                    LabeledContent("Tokens (all time)", value: "\(usage.lifetime.inputTokens.formatted()) in · \(usage.lifetime.outputTokens.formatted()) out")
                    Button("Reset All-Time Total") { usage.resetLifetime() }
                } header: {
                    Text("Claude Usage")
                } footer: {
                    Text("Estimated from Anthropic's list prices for the model each call used. Your bill at platform.claude.com is the real figure.")
                }

                Section {
                    Toggle("Auto-capture", isOn: $autoCapture)
                } header: {
                    Text("Camera")
                } footer: {
                    Text("Takes the first shot by itself once the pictures are found and the iPhone is held steady.")
                }

                Section {
                    NavigationLink("People (\(people.people.count))") { PeopleView() }
                    LabeledContent("Pictures remembered", value: "\(history.entries.count)")
                    Button("Forget Saved Pictures", role: .destructive) { confirmForget = true }
                        .disabled(history.entries.isEmpty)
                } header: {
                    Text("Memory")
                } footer: {
                    Text("PhotoScan keeps a small fingerprint of each picture you save (not the picture itself) so it can warn you when you scan the same print again. Face samples are kept so names can be suggested. Both stay on this iPhone.")
                }

                Section {
                    Toggle("Remove glare", isOn: $settings.removeGlare)
                } footer: {
                    Text("Extra shots from a slightly different angle give the best glare removal. With a single shot, glare spots are filled in from the surrounding area.")
                }
            }
            .navigationTitle("Settings")
            .confirmationDialog("Forget all saved pictures?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { history.clear() }
            } message: {
                Text("PhotoScan will no longer warn about scanning these again. Your pictures in Photos are not affected.")
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        let trimmed = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { settings.apiKey = trimmed }
                        dismiss()
                    }
                }
            }
        }
    }
}
