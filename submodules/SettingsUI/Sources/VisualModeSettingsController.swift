import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext

// The screen of the mod "Настройки визуала": the balance that exists only in this app, whether the own profile shows
// it, and the folders "Для жизни" and "Стрим". Its texts are Russian only, like the rest of the mod.

private let maximumStars: Int64 = 1_000_000_000_000
private let maximumGram: Int64 = 1_000_000_000
private let nanoInGram: Int64 = 1_000_000_000

/// A whole number of Stars; nil when the text is not one. An empty field is zero.
private func parsedStars(_ text: String) -> Int64? {
    if text.isEmpty {
        return 0
    }
    guard text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int64(text), value <= maximumStars else {
        return nil
    }
    return value
}

/// An amount of GRAM in nano, up to 9 digits after a dot or a comma; nil when the text is not one.
private func parsedGram(_ text: String) -> Int64? {
    let parts = text.replacingOccurrences(of: ",", with: ".").components(separatedBy: ".")
    guard parts.count <= 2, parts.allSatisfy({ part in part.allSatisfy({ $0.isASCII && $0.isNumber }) }) else {
        return nil
    }
    var whole: Int64 = 0
    if let first = parts.first, !first.isEmpty {
        guard let value = Int64(first), value <= maximumGram else {
            return nil
        }
        whole = value
    }
    var fraction: Int64 = 0
    if parts.count == 2, !parts[1].isEmpty {
        guard parts[1].count <= 9, let value = Int64(parts[1].padding(toLength: 9, withPad: "0", startingAt: 0)) else {
            return nil
        }
        fraction = value
    }
    return whole * nanoInGram + fraction
}

private func gramText(_ nano: Int64) -> String {
    let whole = String(nano / nanoInGram)
    let fraction = nano % nanoInGram
    if fraction == 0 {
        return whole
    }
    var digits = String(fraction)
    digits = String(repeating: "0", count: max(0, 9 - digits.count)) + digits
    while digits.hasSuffix("0") {
        digits.removeLast()
    }
    return whole + "," + digits
}

private final class VisualModeSettingsControllerArguments {
    let updateStars: (String) -> Void
    let updateGram: (String) -> Void
    let updateShowsGram: (Bool) -> Void
    let sortChats: () -> Void
    
    init(updateStars: @escaping (String) -> Void, updateGram: @escaping (String) -> Void, updateShowsGram: @escaping (Bool) -> Void, sortChats: @escaping () -> Void) {
        self.updateStars = updateStars
        self.updateGram = updateGram
        self.updateShowsGram = updateShowsGram
        self.sortChats = sortChats
    }
}

private enum VisualModeSettingsSection: Int32 {
    case balance
    case profile
    case folders
}

private enum VisualModeSettingsEntry: ItemListNodeEntry {
    case balanceHeader
    case stars(String)
    case gram(String)
    case balanceFooter
    
    case profileHeader
    case showsGram(Bool)
    case profileFooter
    
    case foldersHeader
    case sortChats(isSorting: Bool)
    case foldersFooter
    
    var section: ItemListSectionId {
        switch self {
        case .balanceHeader, .stars, .gram, .balanceFooter:
            return VisualModeSettingsSection.balance.rawValue
        case .profileHeader, .showsGram, .profileFooter:
            return VisualModeSettingsSection.profile.rawValue
        case .foldersHeader, .sortChats, .foldersFooter:
            return VisualModeSettingsSection.folders.rawValue
        }
    }
    
    var stableId: Int32 {
        switch self {
        case .balanceHeader:
            return 0
        case .stars:
            return 1
        case .gram:
            return 2
        case .balanceFooter:
            return 3
        case .profileHeader:
            return 4
        case .showsGram:
            return 5
        case .profileFooter:
            return 6
        case .foldersHeader:
            return 7
        case .sortChats:
            return 8
        case .foldersFooter:
            return 9
        }
    }
    
    static func <(lhs: VisualModeSettingsEntry, rhs: VisualModeSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }
    
    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! VisualModeSettingsControllerArguments
        switch self {
        case .balanceHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "ВИЗУАЛЬНЫЙ БАЛАНС", sectionId: self.section)
        case let .stars(text):
            return ItemListSingleLineInputItem(presentationData: presentationData, systemStyle: .glass, title: NSAttributedString(string: "Звёзды", textColor: presentationData.theme.list.itemPrimaryTextColor), text: text, placeholder: "0", type: .number, alignment: .right, spacing: 16.0, maxLength: 13, sectionId: self.section, textUpdated: { value in
                arguments.updateStars(value)
            }, shouldUpdateText: { value in
                return parsedStars(value) != nil
            }, action: {})
        case let .gram(text):
            return ItemListSingleLineInputItem(presentationData: presentationData, systemStyle: .glass, title: NSAttributedString(string: "GRAM", textColor: presentationData.theme.list.itemPrimaryTextColor), text: text, placeholder: "0", type: .decimal, alignment: .right, spacing: 16.0, maxLength: 20, sectionId: self.section, textUpdated: { value in
                arguments.updateGram(value)
            }, shouldUpdateText: { value in
                return parsedGram(value) != nil
            }, action: {})
        case .balanceFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Сохраняется сразу. Это не настоящие деньги: баланс есть только в этом приложении."), sectionId: self.section)
        case .profileHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "МОЙ ПРОФИЛЬ", sectionId: self.section)
        case let .showsGram(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Показывать GRAM", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.updateShowsGram(value)
            })
        case .profileFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Под именем в «Моём профиле» видно, сколько у тебя GRAM. Выключи, чтобы убрать."), sectionId: self.section)
        case .foldersHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "ПАПКИ", sectionId: self.section)
        case let .sortChats(isSorting):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: isSorting ? "Раскладываю чаты…" : "Разложить чаты по папкам", kind: isSorting ? .disabled : .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.sortChats()
            })
        case .foldersFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Все чаты, которые есть сейчас, попадут в папку «Для жизни». Кто напишет тебе впервые, попадёт в папку «Стрим»."), sectionId: self.section)
        }
    }
}

private struct VisualModeSettingsState: Equatable {
    var stars: String
    var gram: String
    var showsGram: Bool
    var isSorting: Bool = false
}

private func visualModeSettingsEntries(state: VisualModeSettingsState) -> [VisualModeSettingsEntry] {
    return [
        .balanceHeader,
        .stars(state.stars),
        .gram(state.gram),
        .balanceFooter,
        .profileHeader,
        .showsGram(state.showsGram),
        .profileFooter,
        .foldersHeader,
        .sortChats(isSorting: state.isSorting),
        .foldersFooter
    ]
}

public func visualModeSettingsController(context: AccountContext) -> ViewController {
    let visualMode = context.account.network.visualMode
    
    let initialState = VisualModeSettingsState(
        stars: String(visualMode.balance(ton: false).value),
        gram: gramText(visualMode.balance(ton: true).value),
        showsGram: visualMode.showsTonInProfile
    )
    let statePromise = ValuePromise(initialState, ignoreRepeated: true)
    let stateValue = Atomic(value: initialState)
    let updateState: ((VisualModeSettingsState) -> VisualModeSettingsState) -> Void = { f in
        statePromise.set(stateValue.modify { f($0) })
    }
    
    var presentControllerImpl: ((ViewController) -> Void)?
    
    // Only the edited currency is written: a gift may have been paid for with the other one meanwhile.
    let saveBalance: (Int64?, Int64?) -> Void = { stars, nanoTon in
        visualMode.setBalance(stars: stars ?? visualMode.balance(ton: false).value, nanoTon: nanoTon ?? visualMode.balance(ton: true).value)
        if stars != nil {
            context.starsContext?.load(force: true)
        }
        if nanoTon != nil {
            context.tonContext?.load(force: true)
        }
    }
    
    let showMessage: (String, String) -> Void = { title, text in
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        presentControllerImpl?(textAlertController(context: context, title: title, text: text, actions: [
            TextAlertAction(type: .defaultAction, title: presentationData.strings.Common_OK, action: {})
        ]))
    }
    
    let sortChats: () -> Void = {
        updateState { state in
            var state = state
            state.isSorting = true
            return state
        }
        // Goes on when the screen is closed.
        let _ = (context.engine.peers.sortChatsIntoLifeAndStreamFolders()
        |> deliverOnMainQueue).startStandalone(next: { result in
            updateState { state in
                var state = state
                state.isSorting = false
                return state
            }
            var text = "Все чаты теперь в папке «Для жизни». Кто напишет впервые, попадёт в «Стрим»."
            if result.left > 0 {
                text += "\n\nУ Telegram есть предел на число чатов в папке, поэтому старые чаты с людьми не из контактов (\(result.left)) остались в «Стриме»."
            }
            showMessage("Готово", text)
        }, error: { _ in
            updateState { state in
                var state = state
                state.isSorting = false
                return state
            }
            showMessage("Слишком много папок", "Telegram не даёт добавить ещё папки. Удали лишние в настройках папок и попробуй снова.")
        })
    }
    
    let arguments = VisualModeSettingsControllerArguments(
        updateStars: { text in
            guard let value = parsedStars(text) else {
                return
            }
            updateState { state in
                var state = state
                state.stars = text
                return state
            }
            saveBalance(value, nil)
        },
        updateGram: { text in
            guard let value = parsedGram(text) else {
                return
            }
            updateState { state in
                var state = state
                state.gram = text
                return state
            }
            saveBalance(nil, value)
        },
        updateShowsGram: { value in
            updateState { state in
                var state = state
                state.showsGram = value
                return state
            }
            visualMode.setShowsTonInProfile(value)
        },
        sortChats: {
            if stateValue.with({ $0.isSorting }) {
                return
            }
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            presentControllerImpl?(textAlertController(context: context, title: "Разложить чаты?", text: "В твоём аккаунте появятся папки «Для жизни» и «Стрим», их будет видно на всех устройствах. Если такие папки уже есть, они обновятся, и все, кто сейчас в «Стриме», перейдут в «Для жизни».", actions: [
                TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                TextAlertAction(type: .defaultAction, title: "Разложить", action: {
                    sortChats()
                })
            ]))
        }
    )
    
    let signal = combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        statePromise.get()
    )
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text("Настройки визуала"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: visualModeSettingsEntries(state: state), style: .blocks, animateChanges: false)
        return (controllerState, (listState, arguments))
    }
    
    let controller = ItemListController(context: context, state: signal)
    presentControllerImpl = { [weak controller] c in
        controller?.present(c, in: .window(.root))
    }
    return controller
}
