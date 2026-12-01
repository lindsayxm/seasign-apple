import Foundation
import SwiftData

/// Listen's two app-wide parts (task 250): the links and rows, and the one
/// podcast player. Both live for the whole app (the Listen page is rebuilt
/// on each visit, the player must keep playing), are put in the environment
/// by `SeasignApp`, and are wired here: removing a link stops its episode,
/// and the voice features pause the player through `ListenAudioHandoff`.
@MainActor
struct ListenWiring {
    let model: ListenModel
    let player: ListenPlayer

    /// The live parts on the user's store and the system's audio; with
    /// `-debugListen YES` (Debug builds) the sample rows in memory and a
    /// silent player, `-debugListenPlayer YES` also showing it loaded.
    static func make(context: ModelContext) -> ListenWiring {
        #if DEBUG
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "debugListen"),
           let sample = try? ListenModel.sample(showsProblem: defaults.bool(forKey: "debugListenProblem")) {
            let player = defaults.bool(forKey: "debugListenPlayer")
                ? ListenPlayer.debugSample(model: sample)
                : ListenPlayer.silent()
            return wired(model: sample, player: player)
        }
        #endif
        return wired(model: ListenModel(context: context), player: .system())
    }

    static func wired(model: ListenModel, player: ListenPlayer) -> ListenWiring {
        model.onRemoved = { [weak player] id in player?.linkRemoved(id) }
        ListenAudioHandoff.player = player
        return ListenWiring(model: model, player: player)
    }
}
