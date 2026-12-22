import Foundation

struct ChatSpace: Identifiable, Hashable {
    let id: String
    var name: String
    let type: SpaceType
    let lastMessage: String?
    var unreadCount: Int = 0
    var unreadMentionIDs: Set<String> = []
    var lastReadTimestamp: Date? = nil
    var lastMessageTimestamp: Date? = nil
    var isPinned: Bool = false
    /// Set to `true` when the other member's membership state is `INVITED`
    /// (DM request not yet accepted → sending messages is blocked).
    var isRequestPending: Bool = false
    /// True when the current user is INVITED in this DM (incoming message request).
    /// Only meaningful for direct chats and only when explicitly detected via API.
    var isIncomingMessageRequest: Bool = false
    
    enum SpaceType {
        case channel, direct, group
    }
}
