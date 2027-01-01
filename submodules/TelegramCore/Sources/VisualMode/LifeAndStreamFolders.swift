import Foundation
import Postbox
import SwiftSignalKit

public struct LifeAndStreamFoldersResult: Equatable {
    /// People outside the contacts who are in the "life" folder now.
    public let moved: Int
    /// The ones over Telegram's limit of chats per folder: they stay in the "stream" folder.
    public let left: Int
}

public enum LifeAndStreamFoldersError {
    case tooManyFolders
}

private let lifeFolderTitle = "Для жизни"
private let streamFolderTitle = "Стрим"

private func isNamedFolder(_ filter: ChatListFilter, _ name: String) -> Bool {
    if case let .filter(_, title, _, data) = filter, !data.isShared {
        return title.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name.lowercased()
    }
    return false
}

/// `filters` with the folder called `name` updated, or added at the end when there is none.
private func withFolder(_ filters: [ChatListFilter], name: String, _ f: (inout ChatListFilterData) -> Void) -> [ChatListFilter] {
    var filters = filters
    if let index = filters.firstIndex(where: { isNamedFolder($0, name) }), case let .filter(id, title, emoticon, currentData) = filters[index] {
        var data = currentData
        f(&data)
        filters[index] = .filter(id: id, title: title, emoticon: emoticon, data: data)
    } else {
        var data = ChatListFilterData(
            isShared: false,
            hasSharedLinks: false,
            categories: [],
            excludeMuted: false,
            excludeRead: false,
            excludeArchived: true,
            includePeers: ChatListFilterIncludePeers(),
            excludePeers: [],
            color: nil
        )
        f(&data)
        filters.append(.filter(
            id: _internal_generateNewChatListFilterId(filters: filters),
            title: ChatFolderTitle(text: name, entities: [], enableAnimations: true),
            emoticon: nil,
            data: data
        ))
    }
    return filters
}

private func userLimits(transaction: Transaction, accountPeerId: PeerId) -> UserLimitsConfiguration {
    let isPremium = transaction.getPeer(accountPeerId)?.isPremium ?? false
    return UserLimitsConfiguration(appConfiguration: currentAppConfiguration(transaction: transaction), isPremium: isPremium)
}

private let lifeCategories: ChatListFilterPeerCategories = [.contacts, .groups, .channels, .bots]

func _internal_sortChatsIntoLifeAndStreamFolders(postbox: Postbox, accountPeerId: PeerId) -> Signal<LifeAndStreamFoldersResult, LifeAndStreamFoldersError> {
    // The app loads the whole chat list only for an account that has folders (`managedChatListHoles`), so the first
    // folder is made before the chats are looked at.
    let prepare: Signal<Bool, NoError> = postbox.transaction { transaction -> Bool in
        let filters = _internal_currentChatListFilters(transaction: transaction)
        var count = 0
        for filter in filters {
            if case .filter = filter {
                count += 1
            }
        }
        for name in [lifeFolderTitle, streamFolderTitle] {
            if !filters.contains(where: { isNamedFolder($0, name) }) {
                count += 1
            }
        }
        if count > Int(userLimits(transaction: transaction, accountPeerId: accountPeerId).maxFoldersCount) {
            return false
        }
        if !filters.contains(where: { isNamedFolder($0, lifeFolderTitle) }) {
            _internal_updateChatListFiltersInteractively(transaction: transaction, { filters in
                return withFolder(filters, name: lifeFolderTitle, { data in
                    data.categories = lifeCategories
                })
            })
        }
        return true
    }
    
    let holesKey: PostboxViewKey = .allChatListHoles(.root)
    let allChatsLoaded: Signal<Bool, NoError> = postbox.combinedView(keys: [holesKey])
    |> map { views -> Bool in
        return (views.views[holesKey] as? AllChatListHolesView)?.latestHole == nil
    }
    |> filter { $0 }
    // Without a connection the chats the phone already knows are sorted.
    |> timeout(60.0, queue: Queue.mainQueue(), alternate: .single(true))
    |> take(1)
    
    let sort: Signal<LifeAndStreamFoldersResult, NoError> = postbox.transaction { transaction -> LifeAndStreamFoldersResult in
        // Newest first.
        var people: [PeerId] = []
        var knownPeople = Set<PeerId>()
        for peer in transaction.getChatListPeers(groupId: .root, filterPredicate: nil, additionalFilter: nil) {
            let userId: PeerId
            if let user = peer as? TelegramUser {
                if user.botInfo != nil {
                    continue
                }
                userId = user.id
            } else if let secretChat = peer as? TelegramSecretChat {
                userId = secretChat.regularPeerId
            } else {
                continue
            }
            if userId == accountPeerId || transaction.isPeerContact(peerId: userId) || knownPeople.contains(userId) {
                continue
            }
            knownPeople.insert(userId)
            people.append(userId)
        }
        
        let limit = Int(userLimits(transaction: transaction, accountPeerId: accountPeerId).maxFolderChatsCount)
        var moved = 0
        _internal_updateChatListFiltersInteractively(transaction: transaction, { filters in
            var pinned: [PeerId] = []
            if let filter = filters.first(where: { isNamedFolder($0, lifeFolderTitle) }), case let .filter(_, _, _, data) = filter {
                pinned = data.includePeers.pinnedPeers.filter { !isLocalOnlyChatListFilterPeer($0) }
            }
            let newPeople = people.filter { !pinned.contains($0) }
            let lifePeople: [PeerId] = pinned + Array(newPeople.prefix(max(0, limit - pinned.count)))
            // The stream folder leaves out exactly the people the other one takes, so nobody is in neither.
            let streamExcluded = Array(people.filter { lifePeople.contains($0) }.prefix(limit))
            moved = streamExcluded.count
            
            var filters = withFolder(filters, name: lifeFolderTitle, { data in
                data.categories = lifeCategories
                data.includePeers.setPeers(lifePeople)
                data.excludePeers.removeAll(where: { lifePeople.contains($0) })
            })
            filters = withFolder(filters, name: streamFolderTitle, { data in
                data.categories = [.nonContacts]
                data.includePeers.setPeers(data.includePeers.peers.filter { !lifePeople.contains($0) })
                data.excludePeers = streamExcluded
            })
            return filters
        })
        return LifeAndStreamFoldersResult(moved: moved, left: people.count - moved)
    }
    
    return prepare
    |> castError(LifeAndStreamFoldersError.self)
    |> mapToSignal { canAdd -> Signal<LifeAndStreamFoldersResult, LifeAndStreamFoldersError> in
        if !canAdd {
            return .fail(.tooManyFolders)
        }
        return allChatsLoaded
        |> mapToSignal { _ -> Signal<LifeAndStreamFoldersResult, NoError> in
            return sort
        }
        |> castError(LifeAndStreamFoldersError.self)
    }
}
