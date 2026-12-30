import Foundation

public struct FlockSplit: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public fileprivate(set) var sessionID: String?
    package fileprivate(set) var landingWorkspace: String?
    /// Relative width among the splits in this view.
    public fileprivate(set) var weight: Double
}

public struct FlockView: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public fileprivate(set) var name: String?
    public fileprivate(set) var splits: [FlockSplit] = []
    public fileprivate(set) var focusedSplitID: UUID?

    public fileprivate(set) var zoomed: Bool?
    public fileprivate(set) var recency: [UUID]?

    fileprivate init(name: String? = nil) {
        id = UUID()
        rename(name)
    }

    fileprivate mutating func rename(_ name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = trimmed.isEmpty ? nil : trimmed
    }

    fileprivate var focusedIndex: Int? {
        splits.firstIndex { $0.id == focusedSplitID }
    }

    fileprivate var isValid: Bool {
        Set(splits.map(\.id)).count == splits.count
            && splits.allSatisfy { $0.sessionID?.isEmpty != true && $0.weight.isFinite && $0.weight > 0 }
            && (splits.isEmpty ? focusedSplitID == nil : focusedIndex != nil)
    }
}

package struct FlockWindowPlacement: Codable, Sendable, Equatable {
    package let display: String?
    private let left: CGFloat
    private let top: CGFloat
    private let size: CGSize

    package init(display: String?, frame: CGRect, visible: CGRect) {
        self.display = display
        left = frame.minX - visible.minX
        top = visible.maxY - frame.maxY
        size = frame.size
    }

    fileprivate var isValid: Bool { size.width > 0 && size.height > 0 }

    package func frame(on screens: [(id: String?, visible: CGRect)], fallback: CGRect) -> CGRect {
        let match = screens.first { display != nil && $0.id == display }
        let visible = match?.visible ?? fallback
        let original = CGRect(x: visible.minX + left, y: visible.maxY - top - size.height, width: size.width, height: size.height)
        // A window can span adjacent displays. A bounding box would also include gaps between displays.
        let covered = Set(screens.map(\.visible)).reduce(CGFloat.zero) { area, screen in
            let overlap = screen.intersection(original)
            return area + overlap.width * overlap.height
        }
        if match != nil && covered == size.width * size.height { return original }

        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let x = min(max(0, left), visible.width - width)
        let y = min(max(0, top), visible.height - height)
        return CGRect(x: visible.minX + x, y: visible.maxY - y - height, width: width, height: height)
    }
}

/// A window always has a selected view, even when no sessions are visible.
public struct FlockWindow: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public private(set) var views: [FlockView]
    public private(set) var selectedViewID: UUID
    package var placement: FlockWindowPlacement?
    package var closed: Bool?
    package var collapsedWorkspaces: Set<String> = []

    public init() {
        let view = FlockView()
        id = UUID()
        views = [view]
        selectedViewID = view.id
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        // A damaged frame must not prevent recovery of every session in the window.
        if let saved = try? values.decode(FlockWindowPlacement.self, forKey: .placement), saved.isValid {
            placement = saved
        }
        closed = try values.decodeIfPresent(Bool.self, forKey: .closed)
        collapsedWorkspaces = try values.decodeIfPresent(Set<String>.self, forKey: .collapsedWorkspaces) ?? []
        views = try values.decode([FlockView].self, forKey: .views)
        selectedViewID = try values.decode(UUID.self, forKey: .selectedViewID)
        guard views.contains(where: { $0.id == selectedViewID }),
              Set(views.map(\.id)).count == views.count,
              views.allSatisfy(\.isValid) else {
            throw DecodingError.dataCorruptedError(forKey: .views, in: values, debugDescription: "Invalid window layout")
        }
    }

    private var selectedIndex: Int {
        views.firstIndex { $0.id == selectedViewID } ?? 0
    }

    public private(set) var selectedView: FlockView {
        get { views[selectedIndex] }
        set { views[selectedIndex] = newValue }
    }

    public mutating func addView(name: String? = nil) {
        let view = FlockView(name: name)
        views.append(view)
        selectedViewID = view.id
    }

    public mutating func selectView(_ id: UUID) {
        guard views.contains(where: { $0.id == id }) else { return }
        selectedViewID = id
    }

    public mutating func closeView(_ id: UUID) {
        guard let index = views.firstIndex(where: { $0.id == id }) else { return }
        views.remove(at: index)
        if views.isEmpty {
            addView()
        } else if selectedViewID == id {
            selectedViewID = views[max(0, index - 1)].id
        }
    }

    public mutating func renameView(_ id: UUID, name: String?) {
        guard let index = views.firstIndex(where: { $0.id == id }) else { return }
        views[index].rename(name)
    }

    public mutating func show(sessionID: String) {
        guard !sessionID.isEmpty else { return }
        if let index = selectedView.focusedIndex {
            selectedView.splits[index].landingWorkspace = nil
            selectedView.splits[index].sessionID = sessionID
        } else {
            addSplit(sessionID: sessionID)
        }
    }

    public mutating func addSplit(sessionID: String) {
        guard !sessionID.isEmpty else { return }
        let index = selectedView.focusedIndex
        let weight = index.map { selectedView.splits[$0].weight } ?? 1
        let split = FlockSplit(id: UUID(), sessionID: sessionID, weight: weight)
        selectedView.splits.insert(split, at: (index ?? -1) + 1)
        selectedView.focusedSplitID = split.id
    }

    public mutating func focusSplit(_ id: UUID) {
        guard selectedView.splits.contains(where: { $0.id == id }) else { return }
        selectedView.focusedSplitID = id
    }

    public mutating func closeSplit(_ id: UUID) {
        guard let index = selectedView.splits.firstIndex(where: { $0.id == id }) else { return }
        selectedView.splits.remove(at: index)
        if selectedView.focusedSplitID == id {
            let remaining = selectedView.splits
            selectedView.focusedSplitID = remaining.isEmpty ? nil : remaining[max(0, index - 1)].id
        }
    }

    package mutating func updateColumns(
        _ columns: [(id: UUID, session: String?, workspace: String?, weight: Double)], focus: UUID, zoomed: Bool, recency: [UUID]
    ) {
        selectedView.zoomed = zoomed
        selectedView.recency = recency
        selectedView.splits = columns.map { FlockSplit(id: $0.id, sessionID: $0.session, landingWorkspace: $0.workspace, weight: $0.weight) }
        selectedView.focusedSplitID = columns.first(where: { $0.id == focus })?.id ?? columns.first?.id
    }

    public mutating func removeSessions(_ ids: Set<String>) {
        for index in views.indices {
            views[index].splits.removeAll { split in split.sessionID.map(ids.contains) == true }
            let remaining = Set(views[index].splits.map(\.id))
            views[index].recency?.removeAll { !remaining.contains($0) }
            if remaining.count < 2, views[index].zoomed == true { views[index].zoomed = false }
            if views[index].focusedIndex == nil {
                views[index].focusedSplitID = views[index].recency?.first ?? views[index].splits.first?.id
            }
        }
    }

    public mutating func setWeights(_ weights: [Double]) {
        guard weights.count == selectedView.splits.count, weights.allSatisfy({ $0.isFinite && $0 > 0 }) else { return }
        for index in weights.indices {
            selectedView.splits[index].weight = weights[index]
        }
    }
}
