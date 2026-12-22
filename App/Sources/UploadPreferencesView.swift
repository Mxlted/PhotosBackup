import SwiftUI

/// Storage, quality and speed. Opened from Settings and from the storage line on
/// Home, so the storage choice comes first and explains itself.
struct UploadPreferencesView: View {
    @EnvironmentObject private var preferences: BackupPreferences

    var body: some View {
        Form {
            Section {
                Toggle("Use Google storage quota", isOn: $preferences.useQuota)
            } header: {
                Text("Google storage")
            } footer: {
                Text(preferences.useQuota
                     ? "New uploads count against your Google storage."
                     : "New uploads identify as an older Pixel phone so they don’t count against your Google storage. This is unofficial, and Google may change how it works.")
            }
            Section {
                Toggle("Storage Saver", isOn: $preferences.storageSaver)
                DisclosureGroup("Why Google Photos may say “Storage saver”") {
                    Text("Google Photos may label these uploads “Storage saver” even when the original file was kept. Check the file size, or Google Photos on the web, for the actual quality.")
                }
                .font(.subheadline)
            } header: {
                Text("Photo quality")
            } footer: {
                Text("Asks Google Photos to reduce file sizes. Leave off to send the original files. This doesn’t change whether uploads count against your storage.")
            }
            Section {
                Picker("Uploads at once", selection: $preferences.concurrentUploads) {
                    ForEach(Array(UploadQueue.concurrencyRange), id: \.self) { count in
                        Text(count == 2 ? "2 · Recommended" : count.formatted()).tag(count)
                    }
                }
                DisclosureGroup("About upload speed") {
                    Text("More uploads can finish large backups sooner, but each needs a full-size temporary copy on your iPhone. Higher values use more storage, battery and data at once. Lowering the setting lets uploads already running finish first.")
                }
                .font(.subheadline)
            } header: {
                Text("Upload speed")
            } footer: {
                Text("Two uploads at once is a good balance for most iPhones.")
            }
        }
        .backupListBackground()
        .navigationTitle("Upload preferences")
        .navigationBarTitleDisplayMode(.inline)
    }
}
