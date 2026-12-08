import Foundation
import CryptoKit

struct AccountProfileSnapshot: Codable {
    let profile: Profile
}
struct AccountProfileUpload: Codable {
    let id: String
    let base: Int
    let body: String
    let hash: String
    var nextPiece: Int
}
struct AccountProfileInfo: Decodable {
    let revision: Int
    var id: String?
    var body: String?
    var parts: Int?
}
struct AccountProfilePiece: Encodable {
    let id: String
    let base: Int
    let index: Int
    let total: Int
    let body: String
}
struct AccountProfileReply: Decodable {
    let complete: Bool
    let revision: Int
}
struct LocalAccountArchive: Codable {
    let state: State
    let identity: Data
}

struct AccountHistorySnapshot: Codable {
    var messages: [Message]
    var peer: Invite?
    var remoteProfile: Profile
    var remoteProfileDate: Date?
}

extension Chat {
    func historySnapshot() -> AccountHistorySnapshot {
        AccountHistorySnapshot(messages:state.messages.sorted {$0.id < $1.id},peer:state.peer,
            remoteProfile:state.remoteProfile,remoteProfileDate:state.remoteProfileDate)
    }
    func historyData(_ snapshot: AccountHistorySnapshot) throws -> Data {
        let encoder=JSONEncoder();encoder.outputFormatting = .sortedKeys
        var normalized=snapshot
        normalized.messages=normalized.messages.sorted {$0.id < $1.id}.map {message in var copy=message;copy.delivery=nil;return copy}
        return try encoder.encode(normalized)
    }
    func historyDigest(_ snapshot: AccountHistorySnapshot) throws -> String {
        SHA256.hash(data:try historyData(snapshot)).map {String(format:"%02x",$0)}.joined()
    }
    func mergeHistory(_ remote: AccountHistorySnapshot) throws {
        if let local=state.peer,let peer=remote.peer,local.id != peer.id {
            throw NSError(domain:"history",code:1,userInfo:[NSLocalizedDescriptionKey:"На устройствах выбраны разные собеседники. История сохранена отдельно."])
        }
        var merged=Dictionary(state.messages.map {($0.id,$0)},uniquingKeysWith: {a,_ in a})
        for incoming in remote.messages {
            if let local=merged[incoming.id] {
                // Deletions are permanent; newer edits win independently of download order.
                if incoming.deleted == true && local.deleted != true ||
                   (local.deleted != true && (incoming.edited ?? incoming.date) > (local.edited ?? local.date)) {
                    merged[incoming.id]=incoming
                }
            } else {merged[incoming.id]=incoming}
        }
        state.messages=merged.values.sorted {$0.date == $1.date ? $0.id < $1.id:$0.date < $1.date}
        if state.peer==nil {state.peer=remote.peer}
        if (remote.remoteProfileDate ?? .distantPast) > (state.remoteProfileDate ?? .distantPast) {
            state.remoteProfile=remote.remoteProfile;state.remoteProfileDate=remote.remoteProfileDate
        }
    }
    func syncAccountHistory() async {
        guard !busy,!authLocked,let account=state.account,state.username != nil else {return}
        do {
            let info: AccountProfileInfo=try await request("selfhistory/\(account.id)")
            guard info.revision >= (state.historyRevision ?? 0) else {throw URLError(.cannotDecodeContentData)}
            if info.revision != (state.historyRevision ?? 0) {
                state.historyUpload=nil
                guard let id=info.id,let count=info.parts,(1...8192).contains(count) else {throw URLError(.cannotDecodeContentData)}
                if historyDownloadID != id {historyDownloadID=id;historyPieces=[:]}
                var body=info.body ?? ""
                if body.isEmpty {
                    for index in (0..<count).filter({historyPieces[$0]==nil}).prefix(32) {
                        guard !busy,!authLocked else {return}
                        let piece: DownloadPiece=try await request("historypiece/\(account.id)",query:[
                            URLQueryItem(name:"revision",value:String(info.revision)),URLQueryItem(name:"index",value:String(index))])
                        historyPieces[index]=piece.body
                    }
                    guard historyPieces.count==count else {
                        connection="Загрузка истории: \(historyPieces.count)/\(count)";return
                    }
                    body=(0..<count).compactMap {historyPieces[$0]}.joined()
                }
                guard let cipher=Data(base64Encoded:body) else {throw URLError(.cannotDecodeContentData)}
                let plain=try ChaChaPoly.open(ChaChaPoly.SealedBox(combined:cipher),using:accountSyncKey("stupidchat-self-history-v1"),authenticating:Data(id.utf8))
                let snapshot=try JSONDecoder().decode(AccountHistorySnapshot.self,from:plain)
                try mergeHistory(snapshot)
                state.historyRevision=info.revision;state.historyHash=try historyDigest(snapshot)
                historyPieces=[:];historyDownloadID=nil
                try save()
            }
            let snapshot=historySnapshot(),hash=try historyDigest(historySnapshot())
            guard state.historyUpload != nil || hash != state.historyHash else {return}
            // An empty new device must download before it can publish anything.
            guard !snapshot.messages.isEmpty || info.revision>0 else {return}
            if state.historyUpload==nil {
                let id=UUID().uuidString
                let plain=try historyData(snapshot)
                let body=try ChaChaPoly.seal(plain,using:accountSyncKey("stupidchat-self-history-v1"),authenticating:Data(id.utf8)).combined.base64EncodedString()
                guard body.utf8.count<=64*1024*1024 else {throw URLError(.dataLengthExceedsMaximum)}
                state.historyUpload=AccountProfileUpload(id:id,base:info.revision,body:body,hash:hash,nextPiece:0)
                try save()
            }
            let uploadBytes=Array((state.historyUpload?.body ?? "").utf8)
            for _ in 0..<32 {
                guard !busy,!authLocked,let upload=state.historyUpload else {return}
                let bytes=uploadBytes,total=(uploadBytes.count+8191)/8192
                let index=min(upload.nextPiece,total-1)
                let piece=AccountProfilePiece(id:upload.id,base:upload.base,index:index,total:total,
                    body:String(decoding:bytes[index*8192..<min((index+1)*8192,bytes.count)],as:UTF8.self))
                let reply: AccountProfileReply
                do {reply=try await request("historychunk/\(account.id)",body:JSONEncoder().encode(piece))}
                catch {if (error as NSError).code==409 {state.historyUpload=nil;try save()};throw error}
                if reply.complete {
                    state.historyRevision=reply.revision;state.historyHash=upload.hash;state.historyUpload=nil
                } else {state.historyUpload?.nextPiece=index+1}
                if reply.complete {try save();return}
            }
            try save()
            if let upload=state.historyUpload {connection="Синхронизация истории: \(upload.nextPiece)/\((upload.body.utf8.count+8191)/8192)"}
        } catch {connection="История ожидает синхронизации: "+error.localizedDescription}
    }
}

extension Chat {
    func accountProfileChanged() {
        guard state.username != nil else {return}
        if (try? profileHash()) != state.accountProfileHash {
            state.accountProfileDirty=true
            persist()
        }
    }

    func profileHash() throws -> String {
        let encoder=JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data:try encoder.encode(state.profile)).map {String(format:"%02x",$0)}.joined()
    }

    func scheduleAccountProfileSync() {
        guard accountProfileTask == nil,state.username != nil else {return}
        accountProfileTask=Task { @MainActor in
            defer {accountProfileTask=nil}
            await syncAccountProfile()
            await syncAccountHistory()
        }
    }

    func syncAccountProfile() async {
        guard !busy,!authLocked,let account=state.account,state.username != nil else {return}
        do {
            let info: AccountProfileInfo=try await request("selfprofile/\(account.id)")
            guard info.revision >= (state.accountProfileRevision ?? 0) else {throw URLError(.cannotDecodeContentData)}
            let hash=try profileHash()
            if let baseline=state.accountProfileHash,hash != baseline {state.accountProfileDirty=true}
            if state.accountProfileHash==nil,state.accountProfileImported != true,
               state.profile.avatar != nil || state.profile.banner != nil ||
               (info.revision==0 && (state.peer != nil || state.profile.name != Profile().name || state.profile.bio != Profile().bio)) {
                state.accountProfileDirty=true
            }
            if state.accountProfileDirty == true {
                if state.accountProfileUpload == nil {
                    let id=UUID().uuidString
                    let plain=try JSONEncoder().encode(AccountProfileSnapshot(profile:state.profile))
                    let body=try ChaChaPoly.seal(plain,using:accountProfileKey(),authenticating:Data(id.utf8)).combined.base64EncodedString()
                    guard body.utf8.count<=6*1024*1024 else {throw URLError(.dataLengthExceedsMaximum)}
                    state.accountProfileUpload=AccountProfileUpload(id:id,base:info.revision,body:body,hash:hash,nextPiece:0)
                    try save()
                }
                while !busy,!authLocked,let upload=state.accountProfileUpload {
                    let bytes=Array(upload.body.utf8)
                    let total=(bytes.count+8191)/8192
                    let index=min(upload.nextPiece,total-1)
                    let piece=AccountProfilePiece(id:upload.id,base:upload.base,index:index,total:total,
                        body:String(decoding:bytes[index*8192..<min((index+1)*8192,bytes.count)],as:UTF8.self))
                    let reply: AccountProfileReply
                    do {reply=try await request("selfchunk/\(account.id)",body:JSONEncoder().encode(piece))}
                    catch {
                        if (error as NSError).code==409 {state.accountProfileUpload=nil;try save()}
                        throw error
                    }
                    if reply.complete {
                        state.accountProfileHash=upload.hash
                        state.accountProfileRevision=reply.revision
                        state.accountProfileImported=false
                        state.accountProfileDirty=(try profileHash()) != upload.hash
                        state.accountProfileUpload=nil
                    } else {state.accountProfileUpload?.nextPiece=index+1}
                    try save()
                }
                return
            }
            guard info.revision>0,info.revision != state.accountProfileRevision || state.accountProfileHash==nil,
                  let id=info.id,let count=info.parts,(1...768).contains(count) else {return}
            if accountProfileDownloadID != id {
                accountProfileDownloadID=id
                accountProfilePieces=[:]
            }
            var body=info.body ?? ""
            if body.isEmpty {
                for index in (0..<count).filter({accountProfilePieces[$0]==nil}).prefix(4) {
                    let part: DownloadPiece=try await request("selfpiece/\(account.id)",query:[
                        URLQueryItem(name:"revision",value:String(info.revision)),URLQueryItem(name:"index",value:String(index))])
                    accountProfilePieces[index]=part.body
                }
                guard accountProfilePieces.count==count else {return}
                body=(0..<count).compactMap {accountProfilePieces[$0]}.joined()
            }
            guard let cipher=Data(base64Encoded:body) else {throw URLError(.cannotDecodeContentData)}
            let plain=try ChaChaPoly.open(ChaChaPoly.SealedBox(combined:cipher),using:accountProfileKey(),authenticating:Data(id.utf8))
            let snapshot=try JSONDecoder().decode(AccountProfileSnapshot.self,from:plain)
            // An edit made while the download was in flight remains pending.
            guard (try profileHash())==hash,state.accountProfileDirty != true else {return}
            state.profile=snapshot.profile
            state.accountProfileHash=try profileHash()
            state.accountProfileRevision=info.revision
            state.accountProfileImported=false
            accountProfilePieces=[:]
            accountProfileDownloadID=nil
            try save()
        } catch {
            connection="Синхронизация профиля ожидает связи"
        }
    }
}
