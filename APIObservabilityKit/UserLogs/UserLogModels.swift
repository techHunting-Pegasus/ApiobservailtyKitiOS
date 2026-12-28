//
//  UserLogModels.swift
//  APIObservabilityKit
//
//  Wire format of POST /api/v1/user-logs/batch.
//

import Foundation

/// Where a log line comes from. The dashboard's type filter uses the same names.
enum UserLogType: String, Codable {
    case console, app, api, player, crash, performance, screen, system
}

enum UserLogLevel: String, Codable {
    case debug, info, warning, error
}

/// One log line. `sessionId + seq` is its identity: a batch sent twice is stored once.
struct UserLogEntry: Codable, Equatable {
    let seq: Int
    let at: String
    let type: UserLogType
    let level: UserLogLevel
    let message: String
    var screen: String?
    /// ID of the full record in its own tab, e.g. the API log's request ID.
    var refId: String?
}

/// Who wrote the lines of one file. Lines of two users are never mixed.
struct UserLogOwner: Codable, Equatable {
    /// New for every launch of the SDK.
    let sessionId: String
    var userId: String?
    var email: String?
}

struct UserLogBatch: Encodable {
    let installId: String
    let sessionId: String
    let userId: String?
    let email: String?
    let deviceModel: String
    let osVersion: String
    let appVersion: String
    /// The server compares this with its own clock to correct a wrong device clock.
    let sentAt: String
    let logs: [UserLogEntry]
}

/// The part of the server's answer the SDK uses.
struct UserLogBatchAnswer: Decodable {
    /// The dashboard's live debug switch for this user.
    let debugEnabled: Bool
}
