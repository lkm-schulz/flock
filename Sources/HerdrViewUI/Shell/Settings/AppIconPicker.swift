import AppKit
import ShellKit
import SwiftUI

/// Dock icon override. Icons come from the renderings `scripts/bundle.sh` writes to `Resources/AppIcons`; a bundle
/// without them (bare SwiftPM executable, `--no-icon`) has no catalog and offers no choice.
@MainActor
public enum AppIconController {
    private static let catalog: AppIconCatalog? = Bundle.main
        .url(forResource: "icons", withExtension: "json", subdirectory: "AppIcons")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { AppIconCatalog(json: $0) }

    static var available: AppIconCatalog? { catalog }

    /// Icon the bundle was built with: what Finder and Launchpad show, and the default of the picker.
    static var installedID: String? {
        catalog?.installedID(infoValue: Bundle.main.object(forInfoDictionaryKey: "HerdrViewIcon"))
    }

    static func image(for id: String) -> NSImage? {
        Bundle.main.url(forResource: id, withExtension: "png", subdirectory: "AppIcons").flatMap { NSImage(contentsOf: $0) }
    }

    /// Shows the icon stored under `PreferenceKey.appIcon`; the installed icon again when nothing is stored.
    /// Setting `applicationIconImage` to nil restores the icon of the bundle.
    public static func applyStored() {
        guard let catalog, let installed = installedID else { return }
        let stored = UserDefaults.standard.string(forKey: PreferenceKey.appIcon) ?? ""
        NSApplication.shared.applicationIconImage = catalog.override(stored: stored, installed: installed).flatMap(image)
    }
}

/// Settings section with one thumbnail per icon.
struct AppIconPicker: View {
    @AppStorage(PreferenceKey.appIcon) private var stored = ""

    var body: some View {
        if let catalog = AppIconController.available, let installed = AppIconController.installedID {
            let selected = catalog.override(stored: stored, installed: installed) ?? installed
            Section {
                HStack(spacing: 20) {
                    ForEach(catalog.icons) { icon in
                        Button {
                            stored = icon.id == installed ? "" : icon.id
                            AppIconController.applyStored()
                        } label: {
                            VStack(spacing: 6) {
                                thumbnail(icon.id, selected: icon.id == selected)
                                Text(icon.name).font(.caption)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(icon.name)
                        .accessibilityAddTraits(icon.id == selected ? .isSelected : [])
                    }
                }
                .frame(maxWidth: .infinity)
            } header: {
                Text("App Icon")
            } footer: {
                Text("Changes the Dock icon while HerdrView runs. Finder and Launchpad keep the installed icon; macOS has no public API to change it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func thumbnail(_ id: String, selected: Bool) -> some View {
        Group {
            if let image = AppIconController.image(for: id) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "questionmark.app").resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }
        .frame(width: 72, height: 72)
        .padding(6)
        .background(selected ? AnyShapeStyle(.selection.opacity(0.25)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2))
    }
}
