import SwiftUI

struct CodexSettingsView: View {
    var openBackup: (BackupTransferMode) -> Void = { _ in }
    var isTransferring = false
    var cloudSync: (any CloudSyncPresenting)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(CodexThemeSettings.Keys.appearanceMode) private var appearanceMode = CodexThemeSettings.defaultAppearanceMode
    @AppStorage(CodexThemeSettings.Keys.contrast) private var contrast = CodexThemeSettings.defaultContrast
    @AppStorage(CodexThemeSettings.Keys.canvas) private var canvas = CodexThemeSettings.defaultCanvas
    @AppStorage(OpenChamberSyncPreference.enabledKey) private var automaticSync = OpenChamberSyncPreference.defaultEnabled

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: CodexTheme.sectionSpacing) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Settings")
                    .font(ProfileManagerTypography.title)
                    .foregroundStyle(CodexTheme.primaryText)

            }

            if let cloudSync { CloudSyncSettingsSection(presentation: cloudSync) }

            CodexCard(tier: .regular, shadow: false) {
                VStack(alignment: .leading, spacing: 16) {
                    CodexSettingsPickerRow(title: "Appearance") {
                        Picker("Appearance", selection: $appearanceMode) {
                            ForEach(CodexThemeAppearanceMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }

                    Divider()
                        .overlay(CodexTheme.surfaceBorder(for: .subtle))

                    CodexSettingsPickerRow(title: "Contrast") {
                        Picker("Contrast", selection: $contrast) {
                            ForEach(CodexThemeContrast.allCases) { contrast in
                                Text(contrast.title).tag(contrast)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }

                    if appearanceMode.forcedVariant == .dark || (appearanceMode == .system && colorScheme == .dark) {
                        Divider()
                            .overlay(CodexTheme.surfaceBorder(for: .subtle))

                        CodexSettingsPickerRow(title: "Canvas") {
                            Picker("Canvas", selection: $canvas) {
                                ForEach(CodexThemeCanvas.allCases) { canvas in
                                    Text(canvas.title).tag(canvas)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .accessibilityLabel("Canvas")
                            .accessibilityValue(canvas.title)
                        }
                    }
                }
            }

            CodexCard(tier: .regular, shadow: false) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Toggle("Automatically sync OpenChamber", isOn: $automaticSync)
                            .toggleStyle(CodexCheckboxStyle())
                        Text("Automatically sync OpenChamber")
                            .font(ProfileManagerTypography.bodyStrong)
                    }
                    Text("Sync a private OpenChamber server automatically. For a shared service, use Sync now. Only sign-ins you removed in CodexPlusBar are cleaned up.")
                        .font(ProfileManagerTypography.small)
                        .foregroundStyle(CodexTheme.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            CodexCard(tier: .regular, shadow: false) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Backup & Transfer").font(ProfileManagerTypography.bodyStrong)
                    HStack(spacing: 10) {
                        Button("Export Backup…") { openBackup(.export) }
                            .buttonStyle(CodexSecondaryButtonStyle())
                        Button("Restore Backup…") { openBackup(.restore) }
                            .buttonStyle(CodexSecondaryButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(width: 460, alignment: .topLeading)
      }
        .frame(width: 460, height: cloudSync == nil ? 440 : 680)
        .background(CodexBackdrop())
        .codexThemeRefreshScope()
        .disabled(isTransferring)
    }
}

private struct CodexSettingsPickerRow<Control: View>: View {
    @Environment(\.codexThemeRefreshContext) private var themeContext
    let title: String
    let control: Control

    init(title: String, @ViewBuilder control: () -> Control) {
        self.title = title
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Text(title)
                .font(ProfileManagerTypography.bodyStrong)
                .foregroundStyle(CodexTheme.palette(for: themeContext.preset).primaryText.color)
                .frame(width: 96, alignment: .leading)

            control
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
