// Not in the private app's Release build: see PhoneListener.swift.
#if os(macOS) && (DEBUG || FLEET_PUBLIC)
import CryptoKit
import Foundation

/// A phone that paired, as the Mac keeps it. It has no field for writing, so no update can turn a reading phone into one
/// that types: that needs a new record and a new pairing.
struct PairedPhone: Codable, Equatable, Sendable, Identifiable {
    let id: PhoneID
    let name: String
    let paired: Date
    /// What it may read: the parts that existed when it paired. A part added later isn't in it.
    let parts: Set<PhonePart>
    /// Parts a newer Fleet gave it that this one doesn't know. They give nothing here, and are saved again as they were, so
    /// the phone still has them once this Mac is back on the newer one.
    private let unknown: Set<String>
    /// The hash of its key. The key itself is only on the phone.
    let check: Data

    init(id: PhoneID, name: String, paired: Date, parts: Set<PhonePart>, check: Data) {
        self.id = id; self.name = name; self.paired = paired; self.parts = parts; self.check = check; unknown = []
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(PhoneID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        paired = try c.decode(Date.self, forKey: .paired)
        let names = Set(try c.decode([String].self, forKey: .parts))
        parts = Set(names.compactMap(PhonePart.init))
        unknown = names.filter { PhonePart(rawValue: $0) == nil }
        check = try c.decode(Data.self, forKey: .check)
    }

    private enum CodingKeys: String, CodingKey { case id, name, paired, parts, check }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(paired, forKey: .paired)
        try c.encode(unknown.union(parts.map(\.rawValue)).sorted(), forKey: .parts)
        try c.encode(check, forKey: .check)
    }
}

/// Everything the Mac keeps about phones, saved as one item: its own private key (P-256, 32 bytes) and the paired phones.
struct PhoneVault: Codable, Equatable, Sendable {
    var identity: Data
    var phones: [PairedPhone] = []
}

/// Where the vault is saved: the Keychain (PhoneKeychain.swift), or memory in tests.
protocol PhoneVaultStore: Sendable {
    /// Nil when nothing was ever saved. A vault that is there and can't be read throws, so it's never taken for an empty one
    /// and written over.
    func load() throws -> PhoneVault?
    /// Nil deletes it.
    func save(_ vault: PhoneVault?) throws
}

/// Who may connect: the paired phones and, for 2 minutes, one unused one-time key. It has no network code. The listener
/// owns the only copy and touches it from one queue, so two knocks are never looked at together.
struct PhoneBook {
    enum Caller: Equatable { case phone(PhoneID), pairing }

    private struct Offer { let check: SHA256Digest; let ends: ContinuousClock.Instant }

    private let store: any PhoneVaultStore
    private(set) var vault: PhoneVault
    private var offer: Offer?
    /// The name of a phone that was removed while the store refused to save that, so it would be back after a restart.
    private(set) var unsaved: String?

    init(store: any PhoneVaultStore) throws {
        self.store = store
        vault = try store.load() ?? PhoneVault(identity: P256.Signing.PrivateKey().rawRepresentation)
    }

    var phones: [PairedPhone] { vault.phones }
    var offering: Bool { offer != nil }

    func phone(_ id: PhoneID) -> PairedPhone? { vault.phones.first { $0.id == id } }

    /// A new one-time key, in place of any earlier one. It's kept in memory only, as its hash.
    mutating func open(for life: Duration, now: ContinuousClock.Instant = .now) -> PhoneKey {
        let key = PhoneKey.random()
        offer = Offer(check: key.hash, ends: now + life)
        return key
    }

    mutating func closeOffer() { offer = nil }

    /// Who knocked, or nil. The one-time key is used up right here, before anything is sent, so of two phones racing for it
    /// one gets `.pairing` and the other nil. Every knock costs one hash and one comparison, whether its id is known or not.
    mutating func admit(_ knock: PhoneKnock, now: ContinuousClock.Instant = .now) -> Caller? {
        let hash = knock.key.hash
        if knock.id == .pairing {
            guard let offer, now < offer.ends else { offer = nil; return nil }
            guard hash == offer.check else { return nil }
            self.offer = nil
            return .pairing
        }
        let phone = phone(knock.id)
        // CryptoKit compares a digest in constant time.
        let right = hash == (phone?.check ?? Data(count: SHA256.byteCount))
        return right && phone != nil ? .phone(knock.id) : nil
    }

    /// Makes the lasting id and key for a phone that `admit` called `.pairing`. The record is saved before the phone hears
    /// of it, so a phone never holds a key this Mac forgot.
    mutating func pair(name: String, now: Date = Date()) throws -> PairAnswer {
        let answer = PairAnswer(id: .random(), key: .random())
        var next = vault
        next.phones.append(PairedPhone(id: answer.id, name: name, paired: now, parts: Set(PhonePart.allCases), check: Data(answer.key.hash)))
        try store.save(next)
        vault = next
        unsaved = nil
        return answer
    }

    /// Forgets a phone. It's gone from memory even when the save throws, but then it would be back after a restart, so the
    /// caller has to say so. With no phone left nothing stays saved.
    mutating func remove(_ id: PhoneID) throws {
        guard let gone = phone(id) else { return try saveAgain() }
        vault.phones.removeAll { $0.id == id }
        unsaved = gone.name
        try saveAgain()
    }

    /// Saves a removal that couldn't be saved before.
    mutating func saveAgain() throws {
        guard unsaved != nil else { return }
        try store.save(vault.phones.isEmpty ? nil : vault)
        unsaved = nil
    }

    /// A new identity once no phone knows the old one. The listener calls this only when it has stopped: a phone that's
    /// pairing has already pinned the identity it connected to.
    mutating func renew() {
        if vault.phones.isEmpty { vault.identity = P256.Signing.PrivateKey().rawRepresentation }
    }
}
#endif
