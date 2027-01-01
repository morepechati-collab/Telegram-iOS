import Foundation
import Postbox
import MtProtoKit
import SwiftSignalKit
internal import TelegramApi

/// The visual mode: a Stars and TON balance and gifts that exist only in this app. `Network` asks it about every
/// request first (`handle`), so nothing here can spend real money: a request that would is answered on the device or
/// refused, and never reaches Telegram.
public final class VisualMode {
    private static let nano: Int64 = 1_000_000_000
    private static let blocked = "REAL_PAYMENTS_DISABLED"

    struct Gift: Codable, Equatable {
        var slug: String
        /// `PeerId.toInt64()` of the profile that shows the gift.
        var owner: Int64
        var date: Int32
        /// The message id (a user's gift) or the saved id (a channel's gift). Always negative, so never a real one.
        var id: Int32
        /// The serialized `Api.StarGift`.
        var data: Data
    }

    struct State: Codable, Equatable {
        var stars: Int64 = 250_000
        var nanoTon: Int64 = 10_000 * VisualMode.nano
        var gifts: [Gift] = []
        /// Slugs that left the market on this device.
        var sold: [String] = []
        var lastId: Int32 = -1_000_000_000
        /// Whether the account's own profile shows the TON balance.
        var showsTon: Bool = true

        init() {
        }

        private enum CodingKeys: String, CodingKey {
            case stars
            case nanoTon
            case gifts
            case sold
            case lastId
            case showsTon
        }

        // Every key is optional: a file written by an older version of the mod must still open.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = State()
            self.stars = try container.decodeIfPresent(Int64.self, forKey: .stars) ?? defaults.stars
            self.nanoTon = try container.decodeIfPresent(Int64.self, forKey: .nanoTon) ?? defaults.nanoTon
            self.gifts = try container.decodeIfPresent([Gift].self, forKey: .gifts) ?? defaults.gifts
            self.sold = try container.decodeIfPresent([String].self, forKey: .sold) ?? defaults.sold
            self.lastId = try container.decodeIfPresent(Int32.self, forKey: .lastId) ?? defaults.lastId
            self.showsTon = try container.decodeIfPresent(Bool.self, forKey: .showsTon) ?? defaults.showsTon
        }
    }

    private struct Setup {
        let accountPeerId: PeerId
        let postbox: Postbox
    }

    private let path: String
    private let state: Atomic<State>
    private let setup = Atomic<Setup?>(value: nil)
    private let profileTonPromise: ValuePromise<Int64?>

    init(basePath: String) {
        self.path = basePath + "/visual-mode.json"
        var loaded = State()
        if let data = try? Data(contentsOf: URL(fileURLWithPath: self.path)) {
            if let decoded = try? JSONDecoder().decode(State.self, from: data) {
                loaded = decoded
            } else {
                // Keep the unreadable file: the next save would replace it.
                let broken = self.path + ".broken"
                let _ = try? FileManager.default.removeItem(atPath: broken)
                let _ = try? FileManager.default.moveItem(atPath: self.path, toPath: broken)
            }
        }
        self.state = Atomic(value: loaded)
        self.profileTonPromise = ValuePromise(VisualMode.profileTon(loaded), ignoreRepeated: true)
    }

    func attach(accountPeerId: PeerId, postbox: Postbox) {
        let _ = self.setup.swap(Setup(accountPeerId: accountPeerId, postbox: postbox))
    }

    private var accountPeerId: PeerId? {
        return self.setup.with { $0?.accountPeerId }
    }

    /// Runs `f` on the state under its lock and saves the result if it changed.
    private func update<R>(_ f: (inout State) -> R) -> R {
        var result: R?
        let saved = self.state.modify { current in
            var updated = current
            result = f(&updated)
            if updated != current, let data = try? JSONEncoder().encode(updated) {
                let _ = try? data.write(to: URL(fileURLWithPath: self.path), options: .atomic)
            }
            return updated
        }
        self.profileTonPromise.set(VisualMode.profileTon(saved))
        return result!
    }

    // MARK: - Balance

    public func balance(ton: Bool) -> StarsAmount {
        return self.state.with { state in
            return StarsAmount(value: ton ? state.nanoTon : state.stars, nanos: 0)
        }
    }

    public func setBalance(stars: Int64, nanoTon: Int64) {
        self.update { state in
            state.stars = max(0, stars)
            state.nanoTon = max(0, nanoTon)
        }
    }

    private static func profileTon(_ state: State) -> Int64? {
        return state.showsTon && state.nanoTon > 0 ? state.nanoTon : nil
    }

    /// The TON balance (in nano) the account's own profile shows, nil when it shows none.
    public var profileTon: Int64? {
        return self.state.with { VisualMode.profileTon($0) }
    }

    public var profileTonSignal: Signal<Int64?, NoError> {
        return self.profileTonPromise.get()
    }

    public var showsTonInProfile: Bool {
        return self.state.with { $0.showsTon }
    }

    public func setShowsTonInProfile(_ value: Bool) {
        self.update { state in
            state.showsTon = value
        }
    }

    private func apiBalance(ton: Bool) -> Api.StarsAmount {
        let value = self.balance(ton: ton).value
        if ton {
            return .starsTonAmount(.init(amount: value))
        } else {
            return .starsAmount(.init(amount: value, nanos: 0))
        }
    }

    // MARK: - Gifts

    /// The profile's gift counter: `real` is the server's.
    func giftCount(peerId: PeerId, real: Int32?) -> Int32? {
        let owner = peerId.toInt64()
        let own = self.state.with { state in
            return Int32(state.gifts.filter({ $0.owner == owner }).count)
        }
        return own == 0 ? real : (real ?? 0) + own
    }

    private static func serialize(_ gift: Api.StarGift) -> Data {
        let buffer = Buffer()
        gift.serialize(buffer, true)
        return buffer.makeData()
    }

    private static func parse(_ gift: Gift) -> Api.StarGift? {
        return Api.parse(Buffer(data: gift.data)) as? Api.StarGift
    }

    private static func apiPeer(_ peerId: PeerId) -> Api.Peer {
        let id = peerId.id._internalGetInt64Value()
        switch peerId.namespace {
        case Namespaces.Peer.CloudChannel:
            return .peerChannel(.init(channelId: id))
        case Namespaces.Peer.CloudGroup:
            return .peerChat(.init(chatId: id))
        default:
            return .peerUser(.init(userId: id))
        }
    }

    private func peerId(_ peer: Api.InputPeer) -> PeerId? {
        switch peer {
        case .inputPeerSelf:
            return self.accountPeerId
        case let .inputPeerUser(data):
            return PeerId(namespace: Namespaces.Peer.CloudUser, id: PeerId.Id._internalFromInt64Value(data.userId))
        case let .inputPeerChat(data):
            return PeerId(namespace: Namespaces.Peer.CloudGroup, id: PeerId.Id._internalFromInt64Value(data.chatId))
        case let .inputPeerChannel(data):
            return PeerId(namespace: Namespaces.Peer.CloudChannel, id: PeerId.Id._internalFromInt64Value(data.channelId))
        default:
            return nil
        }
    }

    /// The gift with `owner` as its owner and off the market.
    private static func owned(_ gift: Api.StarGift, by owner: PeerId) -> Api.StarGift {
        guard case let .starGiftUnique(data) = gift else {
            return gift
        }
        var flags = data.flags
        // owner_name, owner_address, resell_amount, resale_ton_only, host_id, onchain_sale, fixed_sale, my_sale
        for bit in [1, 2, 4, 7, 12, 17, 19, 21] {
            flags &= ~(Int32(1) << Int32(bit))
        }
        flags |= 1 << 0
        return .starGiftUnique(.init(
            flags: flags,
            offerMinAmount: data.offerMinAmount,
            feeBps: data.feeBps,
            id: data.id,
            giftId: data.giftId,
            title: data.title,
            slug: data.slug,
            num: data.num,
            ownerId: apiPeer(owner),
            ownerName: nil,
            ownerAddress: nil,
            attributes: data.attributes,
            availabilityIssued: data.availabilityIssued,
            availabilityTotal: data.availabilityTotal,
            giftAddress: data.giftAddress,
            resellAmount: nil,
            releasedBy: data.releasedBy,
            valueAmount: data.valueAmount,
            valueCurrency: data.valueCurrency,
            valueUsdAmount: data.valueUsdAmount,
            themePeer: data.themePeer,
            peerColor: data.peerColor,
            hostId: nil,
            offerMinStars: data.offerMinStars,
            craftChancePermille: data.craftChancePermille
        ))
    }

    private static func resalePrice(_ gift: Api.StarGift, ton: Bool) -> Int64? {
        guard case let .starGiftUnique(data) = gift, let amounts = data.resellAmount else {
            return nil
        }
        for amount in amounts {
            switch amount {
            case let .starsAmount(value):
                if !ton && value.amount > 0 {
                    return value.amount
                }
            case let .starsTonAmount(value):
                if ton && value.amount > 0 {
                    return value.amount
                }
            }
        }
        return nil
    }

    private func saved(_ gift: Gift) -> Api.SavedStarGift? {
        guard let accountPeerId = self.accountPeerId, let parsed = VisualMode.parse(gift) else {
            return nil
        }
        let owner = PeerId(gift.owner)
        let isUser = owner.namespace == Namespaces.Peer.CloudUser
        var flags: Int32 = 1 << 1
        flags |= isUser ? (1 << 3) : (1 << 11)
        return .savedStarGift(.init(
            flags: flags,
            fromId: VisualMode.apiPeer(accountPeerId),
            date: gift.date,
            gift: VisualMode.owned(parsed, by: owner),
            message: nil,
            msgId: isUser ? gift.id : nil,
            savedId: isUser ? nil : Int64(gift.id),
            convertStars: nil,
            upgradeStars: nil,
            canExportAt: nil,
            transferStars: nil,
            canTransferAt: nil,
            canResellAt: nil,
            collectionId: nil,
            prepaidUpgradeHash: nil,
            dropOriginalDetailsStars: nil,
            giftNum: nil,
            canCraftAt: nil
        ))
    }

    private static func matches(_ gift: Gift, _ reference: Api.InputSavedStarGift) -> Bool {
        switch reference {
        case let .inputSavedStarGiftUser(data):
            return gift.id == data.msgId
        case let .inputSavedStarGiftChat(data):
            return Int64(gift.id) == data.savedId
        case let .inputSavedStarGiftSlug(data):
            return gift.slug == data.slug
        }
    }

    private func find(_ reference: Api.InputSavedStarGift) -> Gift? {
        return self.state.with { state in
            return state.gifts.first(where: { VisualMode.matches($0, reference) })
        }
    }

    private static func now() -> Int32 {
        return Int32(Date().timeIntervalSince1970)
    }

    private func updates(balanceTon: Bool?) -> Api.Updates {
        var updates: [Api.Update] = []
        if let balanceTon {
            updates.append(.updateStarsBalance(.init(balance: self.apiBalance(ton: balanceTon))))
        }
        return .updates(.init(updates: updates, users: [], chats: [], date: VisualMode.now(), seq: 0))
    }

    /// Shows the gift in the chat with its new owner, on this device only.
    private func addMessage(_ gift: Gift, _ apiGift: Api.StarGift, price: CurrencyAmount?, message: Api.TextWithEntities?, nameHidden: Bool) {
        let owner = PeerId(gift.owner)
        guard owner.namespace == Namespaces.Peer.CloudUser, let setup = self.setup.with({ $0 }), let parsed = StarGift(apiStarGift: apiGift) else {
            return
        }
        var text: String?
        var entities: [MessageTextEntity]?
        if case let .textWithEntities(data) = message {
            text = data.text
            entities = messageTextEntitiesFromApiEntities(data.entities)
        }
        let action: TelegramMediaActionType
        switch parsed {
        case .unique:
            action = .starGiftUnique(gift: parsed, isUpgrade: false, isTransferred: price == nil, savedToProfile: true, canExportDate: nil, transferStars: nil, isRefunded: false, isPrepaidUpgrade: false, peerId: owner, senderId: setup.accountPeerId, savedId: Int64(gift.id), resaleAmount: price, canTransferDate: nil, canResaleDate: nil, dropOriginalDetailsStars: nil, assigned: false, fromOffer: false, canCraftAt: nil, isCrafted: false, text: text, entities: entities, nameHidden: nameHidden)
        case .generic:
            action = .starGift(gift: parsed, convertStars: nil, text: text, entities: entities, nameHidden: nameHidden, savedToProfile: true, converted: false, upgraded: false, canUpgrade: false, upgradeStars: nil, isRefunded: false, isPrepaidUpgrade: false, upgradeMessageId: nil, peerId: owner, senderId: setup.accountPeerId, savedId: Int64(gift.id), prepaidUpgradeHash: nil, giftMessageId: nil, upgradeSeparate: false, isAuctionAcquired: false, toPeerId: nil, number: nil)
        }
        let storeMessage = StoreMessage(peerId: owner, namespace: Namespaces.Message.Local, customStableId: nil, globallyUniqueId: Int64.random(in: Int64.min ... Int64.max), groupingKey: nil, threadId: nil, timestamp: gift.date, flags: [], tags: [], globalTags: [], localTags: [], forwardInfo: nil, authorId: setup.accountPeerId, text: "", attributes: [], media: [TelegramMediaAction(action: action)])
        let _ = setup.postbox.transaction({ transaction -> Void in
            let _ = transaction.addMessages([storeMessage], location: .Random)
        }).start()
    }

    // MARK: - Purchases

    private func resaleForm(_ invoice: Api.InputInvoice.Cons_inputInvoiceStarGiftResale, network: Network) -> Signal<Api.payments.PaymentForm, MTRpcError> {
        let ton = (invoice.flags & (1 << 0)) != 0
        return network.request(Api.functions.payments.getUniqueStarGift(slug: invoice.slug))
        |> mapToSignal { result -> Signal<Api.payments.PaymentForm, MTRpcError> in
            guard case let .uniqueStarGift(data) = result, let price = VisualMode.resalePrice(data.gift, ton: ton) else {
                return .fail(VisualMode.error("STARGIFT_NOT_FOR_SALE"))
            }
            let labeledPrice: Api.LabeledPrice = .labeledPrice(.init(label: "Gift", amount: price))
            let apiInvoice: Api.Invoice = .invoice(.init(flags: 0, currency: ton ? "TON" : "XTR", prices: [labeledPrice], maxTipAmount: nil, suggestedTipAmounts: nil, termsUrl: nil, subscriptionPeriod: nil))
            return .single(.paymentFormStarGift(.init(formId: 1, invoice: apiInvoice)))
        }
    }

    private func buyResale(_ invoice: Api.InputInvoice.Cons_inputInvoiceStarGiftResale, network: Network) -> Signal<Api.payments.PaymentResult, MTRpcError> {
        guard let owner = self.peerId(invoice.toId) else {
            return .fail(VisualMode.error("PEER_ID_INVALID"))
        }
        let ton = (invoice.flags & (1 << 0)) != 0
        let nameHidden = (invoice.flags & (1 << 2)) == 0
        return network.request(Api.functions.payments.getUniqueStarGift(slug: invoice.slug))
        |> mapToSignal { result -> Signal<Api.payments.PaymentResult, MTRpcError> in
            guard case let .uniqueStarGift(data) = result, let price = VisualMode.resalePrice(data.gift, ton: ton) else {
                return .fail(VisualMode.error("STARGIFT_NOT_FOR_SALE"))
            }
            let apiGift = VisualMode.owned(data.gift, by: owner)
            return self.finishPurchase(slug: invoice.slug, owner: owner, apiGift: apiGift, price: price, ton: ton, message: invoice.message, nameHidden: nameHidden)
        }
    }

    private func buyPlain(_ invoice: Api.InputInvoice.Cons_inputInvoiceStarGift, network: Network) -> Signal<Api.payments.PaymentResult, MTRpcError> {
        guard let owner = self.peerId(invoice.peer) else {
            return .fail(VisualMode.error("PEER_ID_INVALID"))
        }
        let includeUpgrade = (invoice.flags & (1 << 2)) != 0
        let nameHidden = (invoice.flags & (1 << 0)) != 0
        return network.request(Api.functions.payments.getStarGifts(hash: 0))
        |> mapToSignal { result -> Signal<Api.payments.PaymentResult, MTRpcError> in
            guard case let .starGifts(data) = result else {
                return .fail(VisualMode.error("STARGIFT_INVALID"))
            }
            for apiGift in data.gifts {
                guard case let .starGift(gift) = apiGift, gift.id == invoice.giftId else {
                    continue
                }
                let price = gift.stars + (includeUpgrade ? (gift.upgradeStars ?? 0) : 0)
                // An ordinary gift has no slug of its own; this one also fits the format of the mod's server.
                let slug = "gift\(gift.id)-\(Int32.random(in: 1 ... 999_999_998))"
                return self.finishPurchase(slug: slug, owner: owner, apiGift: apiGift, price: price, ton: false, message: invoice.message, nameHidden: nameHidden)
            }
            return .fail(VisualMode.error("STARGIFT_INVALID"))
        }
    }

    private func finishPurchase(slug: String, owner: PeerId, apiGift: Api.StarGift, price: Int64, ton: Bool, message: Api.TextWithEntities?, nameHidden: Bool) -> Signal<Api.payments.PaymentResult, MTRpcError> {
        return Signal { subscriber in
            var gift: Gift?
            let errorText: String? = self.update { state -> String? in
                if state.sold.contains(slug) || state.gifts.contains(where: { $0.slug == slug }) {
                    return "STARGIFT_ALREADY_BOUGHT"
                }
                if price > (ton ? state.nanoTon : state.stars) {
                    return "BALANCE_TOO_LOW"
                }
                if ton {
                    state.nanoTon -= price
                } else {
                    state.stars -= price
                }
                state.lastId -= 1
                let bought = Gift(slug: slug, owner: owner.toInt64(), date: VisualMode.now(), id: state.lastId, data: VisualMode.serialize(apiGift))
                state.gifts.append(bought)
                state.sold.append(slug)
                gift = bought
                return nil
            }
            if let gift, errorText == nil {
                self.addMessage(gift, apiGift, price: CurrencyAmount(amount: StarsAmount(value: price, nanos: 0), currency: ton ? .ton : .stars), message: message, nameHidden: nameHidden)
                subscriber.putNext(.paymentResult(.init(updates: self.updates(balanceTon: ton))))
                subscriber.putCompletion()
            } else {
                subscriber.putError(VisualMode.error(errorText ?? VisualMode.blocked))
            }
            return EmptyDisposable
        }
    }

    private func transfer(_ reference: Api.InputSavedStarGift, to peer: Api.InputPeer) -> Signal<Api.Updates, MTRpcError> {
        return Signal { subscriber in
            guard let accountPeerId = self.accountPeerId, let owner = self.peerId(peer) else {
                subscriber.putError(VisualMode.error(VisualMode.blocked))
                return EmptyDisposable
            }
            var moved: (Gift, Api.StarGift)?
            self.update { state in
                guard let index = state.gifts.firstIndex(where: { VisualMode.matches($0, reference) && $0.owner == accountPeerId.toInt64() }) else {
                    return
                }
                var gift = state.gifts[index]
                guard let parsed = VisualMode.parse(gift) else {
                    return
                }
                let apiGift = VisualMode.owned(parsed, by: owner)
                state.lastId -= 1
                gift.owner = owner.toInt64()
                gift.date = VisualMode.now()
                gift.id = state.lastId
                gift.data = VisualMode.serialize(apiGift)
                state.gifts.remove(at: index)
                state.gifts.append(gift)
                moved = (gift, apiGift)
            }
            guard let (gift, apiGift) = moved else {
                // A real gift: transferring it can cost real Stars.
                subscriber.putError(VisualMode.error(VisualMode.blocked))
                return EmptyDisposable
            }
            self.addMessage(gift, apiGift, price: nil, message: nil, nameHidden: false)
            subscriber.putNext(self.updates(balanceTon: nil))
            subscriber.putCompletion()
            return EmptyDisposable
        }
    }

    // MARK: - Requests

    private static func error(_ text: String) -> MTRpcError {
        return MTRpcError(errorCode: 400, errorDescription: text)
    }

    /// A parameter of the request. Names are compared without case and underscores: the schema's and Swift's differ.
    private static func argument<T>(_ description: FunctionDescription, _ name: String, as type: T.Type) -> T? {
        for (key, value) in description.parameters {
            if key.replacingOccurrences(of: "_", with: "").lowercased() == name.lowercased() {
                return value.value as? T
            }
        }
        return nil
    }

    private static func typed<R, T>(_ signal: Signal<R, MTRpcError>) -> Signal<T, MTRpcError> {
        return signal
        |> mapToSignal { value -> Signal<T, MTRpcError> in
            guard let value = value as? T else {
                return .fail(MTRpcError(errorCode: 500, errorDescription: "TL_VERIFICATION_ERROR"))
            }
            return .single(value)
        }
    }

    private static let spendingFunctions: Set<String> = [
        "payments.sendStarsForm",
        "payments.sendPaymentForm",
        "payments.assignAppStoreTransaction",
        "payments.assignPlayMarketTransaction",
        "payments.canPurchaseStore",
        "payments.launchPrepaidGiveaway",
        "payments.getStarsRevenueWithdrawalUrl",
        "payments.withdrawStarsRevenueToWallet",
        "payments.fulfillStarsSubscription",
        "payments.convertStarGift",
        "payments.upgradeStarGift",
        "payments.transferStarGift",
        "payments.getStarGiftWithdrawalUrl",
        "payments.withdrawStarGift",
        "payments.depositStarGift",
        "payments.deleteStarGift",
        "payments.updateStarGiftPrice",
        "payments.craftStarGift",
        "payments.buyStarGiftOnchain",
        "payments.updateStarGiftOnchainPrice",
        "payments.sendStarGiftOnchainOffer",
        "payments.acceptStarGiftOnchainOffer",
        "payments.sendStarGiftOffer",
        "payments.createOnrampSession",
        "messages.sendPaidReaction",
        "wallet.sendTransfer",
        "wallet.stake",
        "wallet.unstake",
        "wallet.tonConnectSubmitResponse"
    ]

    private static let conditionalFunctions: Set<String> = [
        "messages.sendMessage",
        "messages.sendMedia",
        "messages.forwardMessages",
        "messages.sendMultiMedia",
        "messages.sendInlineBotResult",
        "channels.searchPosts",
        "phone.sendGroupCallMessage",
        "payments.changeStarsSubscription",
        "payments.resolveStarGiftOffer",
        "messages.toggleSuggestedPostApproval",
        "account.toggleNoPaidMessagesException",
        "toncenter.performApiRequest"
    ]

    private static func spendsRealFunds(_ description: FunctionDescription) -> Bool {
        if self.spendingFunctions.contains(description.name) {
            return true
        }
        guard self.conditionalFunctions.contains(description.name) else {
            return false
        }
        let flags = self.argument(description, "flags", as: Int32.self) ?? 0
        switch description.name {
        case "payments.changeStarsSubscription":
            if case .boolTrue = self.argument(description, "canceled", as: Api.Bool.self) {
                return false
            }
            return true
        case "payments.resolveStarGiftOffer":
            return (flags & (1 << 0)) == 0
        case "messages.toggleSuggestedPostApproval":
            return (flags & (1 << 1)) == 0
        case "account.toggleNoPaidMessagesException":
            return (flags & (1 << 0)) != 0
        case "toncenter.performApiRequest":
            let endpoint = self.argument(description, "endpoint", as: String.self) ?? ""
            let payload = self.argument(description, "payload", as: String.self) ?? ""
            return endpoint.contains("sendBoc") || payload.contains("sendBoc")
        default:
            if let stars = self.argument(description, "allowPaidStars", as: Int64.self), stars > 0 {
                return true
            }
            if let post = self.argument(description, "suggestedPost", as: Api.SuggestedPost.self), case let .suggestedPost(data) = post, data.price != nil {
                return true
            }
            if let media = self.argument(description, "media", as: Api.InputMedia.self), case .inputMediaStakeDice = media {
                return true
            }
            return false
        }
    }

    /// Nil when the request is free and goes to the server.
    func handle<T>(_ description: FunctionDescription, network: Network) -> Signal<T, MTRpcError>? {
        switch description.name {
        case "payments.getPaymentForm":
            guard let invoice = VisualMode.argument(description, "invoice", as: Api.InputInvoice.self) else {
                return nil
            }
            switch invoice {
            case let .inputInvoiceStarGiftResale(data):
                return VisualMode.typed(self.resaleForm(data, network: network))
            case let .inputInvoiceStarGiftTransfer(data):
                if self.find(data.stargift) != nil {
                    return .fail(VisualMode.error("NO_PAYMENT_NEEDED"))
                }
                return nil
            default:
                return nil
            }
        case "payments.sendStarsForm":
            switch VisualMode.argument(description, "invoice", as: Api.InputInvoice.self) {
            case let .inputInvoiceStarGiftResale(data):
                return VisualMode.typed(self.buyResale(data, network: network))
            case let .inputInvoiceStarGift(data):
                return VisualMode.typed(self.buyPlain(data, network: network))
            default:
                break
            }
        case "payments.transferStarGift":
            if let gift = VisualMode.argument(description, "stargift", as: Api.InputSavedStarGift.self), let peer = VisualMode.argument(description, "toId", as: Api.InputPeer.self) {
                return VisualMode.typed(self.transfer(gift, to: peer))
            }
        case "payments.getSavedStarGift":
            // Vector parameters are described as [Any].
            guard let references = VisualMode.argument(description, "stargift", as: [Any].self) else {
                return nil
            }
            var gifts: [Api.SavedStarGift] = []
            for reference in references {
                guard let reference = reference as? Api.InputSavedStarGift, let gift = self.find(reference), let saved = self.saved(gift) else {
                    return nil
                }
                gifts.append(saved)
            }
            let result: Api.payments.SavedStarGifts = .savedStarGifts(.init(flags: 0, count: Int32(gifts.count), chatNotificationsEnabled: nil, gifts: gifts, nextOffset: nil, chats: [], users: []))
            return VisualMode.typed(.single(result))
        default:
            break
        }
        if VisualMode.spendsRealFunds(description) {
            return .fail(VisualMode.error(VisualMode.blocked))
        }
        return nil
    }

    /// Whether the request may go to the server at all: for requests whose answer is never replaced.
    func blocks(_ description: FunctionDescription) -> Bool {
        return VisualMode.spendsRealFunds(description)
    }

    /// Puts the visual balance and gifts into what the server answered.
    func patch<T>(_ description: FunctionDescription, _ response: T) -> T {
        switch description.name {
        case "payments.getStarsStatus", "payments.getStarsTransactions", "payments.getStarsSubscriptions":
            guard let status = response as? Api.payments.StarsStatus, case let .starsStatus(data) = status else {
                return response
            }
            guard let accountPeerId = self.accountPeerId, let peer = VisualMode.argument(description, "peer", as: Api.InputPeer.self), self.peerId(peer) == accountPeerId else {
                return response
            }
            let flags = VisualMode.argument(description, "flags", as: Int32.self) ?? 0
            let ton: Bool
            switch description.name {
            case "payments.getStarsStatus":
                ton = (flags & (1 << 0)) != 0
            case "payments.getStarsTransactions":
                ton = (flags & (1 << 4)) != 0
            default:
                ton = false
            }
            let result: Api.payments.StarsStatus = .starsStatus(.init(
                flags: data.flags,
                balance: self.apiBalance(ton: ton),
                subscriptions: data.subscriptions,
                subscriptionsNextOffset: data.subscriptionsNextOffset,
                subscriptionsMissingBalance: data.subscriptionsMissingBalance,
                history: data.history,
                nextOffset: data.nextOffset,
                chats: data.chats,
                users: data.users
            ))
            return (result as? T) ?? response
        case "payments.getSavedStarGifts":
            guard let gifts = response as? Api.payments.SavedStarGifts, case let .savedStarGifts(data) = gifts else {
                return response
            }
            // exclude_saved, exclude_unique, collection_id, peer_color_available
            let flags = VisualMode.argument(description, "flags", as: Int32.self) ?? 0
            guard (flags & ((1 << 1) | (1 << 4) | (1 << 6) | (1 << 9))) == 0 else {
                return response
            }
            guard let peer = VisualMode.argument(description, "peer", as: Api.InputPeer.self), let owner = self.peerId(peer) else {
                return response
            }
            let ownerValue = owner.toInt64()
            let own = self.state.with { state in
                return state.gifts.filter { $0.owner == ownerValue }
            }
            guard !own.isEmpty else {
                return response
            }
            var list = data.gifts
            if (VisualMode.argument(description, "offset", as: String.self) ?? "").isEmpty {
                // After the pinned gifts, the newest first.
                let index = list.firstIndex(where: { gift in
                    guard case let .savedStarGift(value) = gift else {
                        return true
                    }
                    return (value.flags & (1 << 12)) == 0
                }) ?? list.count
                list.insert(contentsOf: own.reversed().compactMap { self.saved($0) }, at: index)
            }
            let result: Api.payments.SavedStarGifts = .savedStarGifts(.init(
                flags: data.flags,
                count: data.count + Int32(own.count),
                chatNotificationsEnabled: data.chatNotificationsEnabled,
                gifts: list,
                nextOffset: data.nextOffset,
                chats: data.chats,
                users: data.users
            ))
            return (result as? T) ?? response
        case "payments.getUniqueStarGift":
            guard let unique = response as? Api.payments.UniqueStarGift, case let .uniqueStarGift(data) = unique, case let .starGiftUnique(gift) = data.gift else {
                return response
            }
            guard let visual = self.state.with({ state in state.gifts.first(where: { $0.slug == gift.slug }) }) else {
                return response
            }
            let result: Api.payments.UniqueStarGift = .uniqueStarGift(.init(gift: VisualMode.owned(data.gift, by: PeerId(visual.owner)), chats: data.chats, users: data.users))
            return (result as? T) ?? response
        case "payments.getResaleStarGifts", "payments.getResaleStarGiftsMerged":
            guard let resale = response as? Api.payments.ResaleStarGifts, case let .resaleStarGifts(data) = resale else {
                return response
            }
            let sold = Set(self.state.with { $0.sold })
            guard !sold.isEmpty else {
                return response
            }
            let list = data.gifts.filter { gift in
                guard case let .starGiftUnique(value) = gift else {
                    return true
                }
                return !sold.contains(value.slug)
            }
            let result: Api.payments.ResaleStarGifts = .resaleStarGifts(.init(
                flags: data.flags,
                count: max(0, data.count - Int32(data.gifts.count - list.count)),
                gifts: list,
                nextOffset: data.nextOffset,
                attributes: data.attributes,
                attributesHash: data.attributesHash,
                chats: data.chats,
                counters: data.counters,
                users: data.users
            ))
            return (result as? T) ?? response
        default:
            return response
        }
    }
}
