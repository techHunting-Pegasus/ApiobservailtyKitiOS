//
//  PlayerContent.swift
//  APIObservabilityKit
//
//  The content ID and title the host app gives with
//  `APIAnalytics.shared.setPlayerContent(player, id:title:)`.
//
//  Why it is stored on the objects themselves (associated objects): the value
//  then lives exactly as long as the item or player, with no global table to
//  clean up. If the player has an item, the values go on that item. If not
//  yet, they wait on the player and are used for its next item.
//

#if canImport(AVFoundation)
import AVFoundation
import Foundation
import ObjectiveC

/// Content ID and title of one playback.
struct PlayerContent: Equatable {
    var id: String?
    var title: String?

    /// The backend keeps at most 200 (id) and 300 (title) characters.
    init(id: String?, title: String?) {
        self.id = Self.clean(id, maxLength: 200)
        self.title = Self.clean(title, maxLength: 300)
    }

    // Unique addresses used as associated-object keys.
    private static var itemKey: UInt8 = 0
    private static var pendingKey: UInt8 = 0

    /// Tags the player's current item, or the next item when it has none.
    static func set(_ content: PlayerContent, on player: AVPlayer) {
        let box = Box(content)
        if let item = player.currentItem {
            objc_setAssociatedObject(item, &itemKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } else {
            objc_setAssociatedObject(player, &pendingKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    /// The content of `item`: its own tag, else the tag waiting on the player
    /// (which then moves to the item, so the next item does not reuse it).
    static func of(item: AVPlayerItem, player: AVPlayer) -> PlayerContent? {
        if let box = objc_getAssociatedObject(item, &itemKey) as? Box {
            return box.content
        }
        guard let pending = objc_getAssociatedObject(player, &pendingKey) as? Box else { return nil }
        objc_setAssociatedObject(player, &pendingKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        objc_setAssociatedObject(item, &itemKey, pending, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return pending.content
    }

    private static func clean(_ text: String?, maxLength: Int) -> String? {
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : String(value.prefix(maxLength))
    }

    /// Associated objects must be class instances.
    private final class Box {
        let content: PlayerContent
        init(_ content: PlayerContent) { self.content = content }
    }
}
#endif
