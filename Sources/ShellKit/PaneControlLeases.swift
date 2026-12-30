import HerdrKit

/// Which client holds the one control session Herdr allows per pane, and which client takes the session next.
///
/// A client holds a pane from `acquire` until `release`. A client may `claim` a pane: from then on only the claimant
/// may control the pane, so the holder yields (it stops its session and releases), and the claimant acquires next.
/// The latest claim wins, as in Herdr, where the last active client sets the pane size.
/// Value type without side effects; `Client` identifies one terminal mirror.
public struct PaneControlLeases<Client: Hashable & Sendable>: Sendable, Equatable {
    private var holders: [PaneID: Client] = [:]
    private var claims: [PaneID: Client] = [:]

    public init() {}

    /// Whether `client` may run the control session of `pane` now: no other client holds or claims it. A claimant
    /// waits until the holder released.
    public func mayControl(_ pane: PaneID, _ client: Client) -> Bool {
        (claims[pane].map { $0 == client } ?? true) && (holders[pane].map { $0 == client } ?? true)
    }

    /// The client holding `pane`, nil while none does.
    public func holder(of pane: PaneID) -> Client? { holders[pane] }

    /// Takes the lease of `pane` for `client`; true on success. Fails while any client holds the lease, also `client`
    /// itself, and while another client claims the pane.
    public mutating func acquire(_ pane: PaneID, for client: Client) -> Bool {
        guard holders[pane] == nil, mayControl(pane, client) else { return false }
        holders[pane] = client
        if claims[pane] == client { claims[pane] = nil }
        return true
    }

    /// Ends the lease of `client`; no effect when another client holds `pane`.
    public mutating func release(_ pane: PaneID, by client: Client) {
        if holders[pane] == client { holders[pane] = nil }
    }

    /// Asks for control of `pane`; replaces an earlier claim of another client. A claim of the holder cancels a claim
    /// against it.
    public mutating func claim(_ pane: PaneID, for client: Client) {
        claims[pane] = holders[pane] == client ? nil : client
    }

    /// Drops the claim of `client`; no effect on a claim of another client.
    public mutating func withdraw(_ pane: PaneID, by client: Client) {
        if claims[pane] == client { claims[pane] = nil }
    }
}
