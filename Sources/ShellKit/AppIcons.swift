import Foundation

/// One selectable app icon: `id` names `Resources/AppIcons/<id>.icon` and its bundled rendering `<id>.png`.
public struct AppIconInfo: Sendable, Hashable, Identifiable, Codable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Contents of `Resources/AppIcons/icons.json`, copied into the bundle by `scripts/bundle.sh`.
public struct AppIconCatalog: Sendable, Hashable, Codable {
    /// Icon that `scripts/bundle.sh` installs without `--icon`.
    public let `default`: String
    public let icons: [AppIconInfo]

    public init(default: String, icons: [AppIconInfo]) {
        self.default = `default`
        self.icons = icons
    }

    /// Nil when `data` is no valid catalog or lists no icons.
    public init?(json data: Data) {
        guard let catalog = try? JSONDecoder().decode(AppIconCatalog.self, from: data), !catalog.icons.isEmpty else { return nil }
        self = catalog
    }

    /// Icon the Dock shows when the user picks nothing: the one the bundle was built with (`HerdrViewIcon` in
    /// Info.plist), the catalog default for a bundle without that key.
    public func installedID(infoValue: Any?) -> String {
        if let id = infoValue as? String, contains(id) { return id }
        return contains(`default`) ? `default` : icons[0].id
    }

    /// Icon to show as override of the installed one: nil when `stored` is empty, unknown (icon removed from the
    /// catalog) or equal to `installed`.
    public func override(stored: String, installed: String) -> String? {
        guard stored != installed, contains(stored) else { return nil }
        return stored
    }

    private func contains(_ id: String) -> Bool { icons.contains { $0.id == id } }
}
