import SwiftUI
import CryptoKit
import Security
import AVFoundation
import Speech
import Network
import UIKit

struct ChatStyle: Codable {var wallpaper:Data?;var background="#101b2c";var bubble="#4f99e8";var font:Double=17;var radius:Double=17}
struct PremiumInfo: Codable {var premium:Bool;var owner:Bool?;var badge:String?;var username:String?}
struct Profile: Codable, Equatable { var name = ""; var bio = "На связи, в своём ритме"; var avatar: Data?; var banner: Data?; var username:String?
    var hasDisplayName:Bool {!name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && !["Я","Собеседник"].contains(name.trimmingCharacters(in:.whitespacesAndNewlines))}
    func displayed(fallback:String="Пользователь") -> Profile {var copy=self;copy.name=hasDisplayName ? name.trimmingCharacters(in:.whitespacesAndNewlines):(username.map {"@"+$0} ?? (!["Я","Собеседник",""].contains(fallback) ? fallback:"Пользователь"));return copy}
}
struct Invite: Codable { let id: String; let key: Data; let name: String; var server: String? = nil }
struct Message: Codable, Identifiable { var id = UUID().uuidString; var text = ""; var kind = "text"; var data: Data?; var date = Date(); var mine = true; var profile: Profile?; var delivery: String?; var target: String?; var edited: Date?; var deleted: Bool?; var replyTo: String?; var chatID: String?
    var visible: Bool { kind != "profile" && deleted != true }
}
struct Account: Codable { let id: String; let token: String }
struct Envelope: Codable { let id: String; let body: String; var parts: Int?; var sender: Invite?; var outgoingTo: Invite?; var outgoing: Bool? }
struct PendingEnvelope: Codable, Identifiable { var id: String {envelope.id}; let recipient: String; let envelope: Envelope; var nextPiece: Int = 0; var silent: Bool?; var pieceSize: Int? }
struct CipherPiece: Codable { let id: String; let index: Int; let total: Int; let body: String }
struct ChunkReply: Decodable { let ok: Bool; let complete: Bool }
struct DownloadPiece: Decodable { let body: String }
struct Inbox: Codable { let messages: [Envelope]; var peerOnline: Bool? }
struct State: Codable { var account: Account?; var peer: Invite?; var messages: [Message] = []; var profile = Profile(); var remoteProfile = Profile(name: "Собеседник"); var server = Deployment.serverURL; var relayAccessKey: String?; var archived: Bool?; var lastReadAt: Date?; var automaticEndpoint: Bool?; var lastEndpointIssuedAt: TimeInterval?; var outbox: [PendingEnvelope]?; var lastProfileHash: String?; var remoteProfileDate: Date?; var pendingChanges: [String:Message]?; var profilePublishedAt: Date?; var profileTransferVersion: Int?; var starred: Set<String>?; var username: String?; var accountProfileHash: String?; var accountProfileRevision: Int?; var accountProfileDirty: Bool?; var accountProfileImported: Bool?; var accountProfileUpload: AccountProfileUpload?; var historyRevision: Int?; var historyHash: String?; var historyUpload: AccountProfileUpload?; var chatStyles: [String:ChatStyle]?; var contacts: [Invite]?; var remoteProfiles: [String:Profile]?; var remoteProfileDates: [String:Date]?; var lastReadByPeer: [String:Date]?; var archivedPeers: Set<String>? }

enum Vault {
    static func key(_ name: String, create: () -> Data) throws -> Data {
        let q: [String: Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"app.tiho.keys",kSecAttrAccount as String:name]
        var read=q; read[kSecReturnData as String]=true
        var result: CFTypeRef?
        let status=SecItemCopyMatching(read as CFDictionary,&result)
        if status==errSecSuccess, let data=result as? Data { return data }
        guard status==errSecItemNotFound else { throw NSError(domain:"Keychain",code:Int(status)) }
        let data=create(); var add=q; add[kSecValueData as String]=data; add[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added=SecItemAdd(add as CFDictionary,nil)
        guard added==errSecSuccess else { throw NSError(domain:"Keychain",code:Int(added)) }; return data
    }
}
@MainActor final class Chat: ObservableObject {
    @Published var state = State()
    @Published var error = ""
    @Published var authLocked=UserDefaults.standard.bool(forKey:"authLocked")
    @Published var busy = false
    @Published var premium: PremiumInfo?
    @Published var voiceDraft: Data?
    @Published var voiceTranscript=""
    var voiceDraftPeer: String?
    private var speechTask: SFSpeechRecognitionTask?
    private var transcriptionID=UUID()
    @Published var recording = false
    @Published var attachmentProgress: Double?
    @Published var peerOnline: Bool?
    @Published var connection = "Подключение…"
    private var pathMonitor:NWPathMonitor?
    private var sawNetworkPath=false
    private var previewMode=false
    private var resolvingEndpoint=false
    private var endpointResolution: Task<Bool,Error>?
    private var lastEndpointAttempt=Date.distantPast
    private var lastForcedEndpointAttempt=Date.distantPast
    private var lastDiscoveredURL: String?
    var accountProfileTask: Task<Void,Never>?
    var historyTask: Task<Void,Never>?
    var lastHistoryCheck=Date.distantPast
    var accountProfileDownloadID: String?
    var accountProfilePieces: [Int:String] = [:]
    var historyDownloadID: String?
    var historyPieces: [Int:String] = [:]
    private var polling=false
    private var directoryPublished=false
    @Published private var storedLegacyCount=0
    private var outboxTask: Task<Void,Never>?
    private var nextSendAttempt=Date.distantPast
    private var retryCount=0
    private var publishingProfile=false
    private var checkedProfile: Profile?
    private var downloads: [String:[Int:String]] = [:]
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var identity: Curve25519.KeyAgreement.PrivateKey?
    private var storageKey: SymmetricKey?
    private let file: URL = {
        #if targetEnvironment(macCatalyst)
        return URL.applicationSupportDirectory.appendingPathComponent("stupidchat",isDirectory:true).appendingPathComponent("history.sealed")
        #else
        return URL.documentsDirectory.appendingPathComponent("history.sealed")
        #endif
    }()
    init(preview: Bool = false) {
        #if DEBUG
        if preview {
            previewMode=true;authLocked=false;state.username=ProcessInfo.processInfo.arguments.contains("--ui-auth-preview") ? nil:"preview"
            state.profile=Profile(name:"Вы",bio:"stay a little stupid ✦")
            state.remoteProfile=Profile(name:"Алекс",bio:"музыка, ночной город и хорошие люди")
            state.peer=Invite(id:"preview-peer",key:Data(),name:"Алекс")
            state.account=Account(id:"preview-local",token:"")
            let now=Date()
            state.messages=[
                Message(text:"Привет! Как тебе stupidchat?",date:now.addingTimeInterval(-900),mine:false),
                Message(text:"Этот хромовый логотип — любовь ✦",date:now.addingTimeInterval(-840)),
                Message(text:"И наконец-то можно болтать из разных сетей",date:now.addingTimeInterval(-780),mine:false),
                Message(text:"Да. Тот же разговор, где бы мы ни были.",date:now.addingTimeInterval(-720)),
                Message(text:"Встретимся вечером?",date:now.addingTimeInterval(-120),mine:false)
            ]
            connection="Демонстрационный режим"
            return
        }
        #endif
        do {
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            identity = try .init(rawRepresentation: Vault.key("identity") { Curve25519.KeyAgreement.PrivateKey().rawRepresentation })
            storageKey = SymmetricKey(data: try Vault.key("storage") { SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) } })
            if FileManager.default.fileExists(atPath:file.path), let key=storageKey {
                let plain=try AES.GCM.open(AES.GCM.SealedBox(combined:Data(contentsOf:file)),using:key)
                state=try JSONDecoder().decode(State.self,from:plain)
            }
            if Deployment.legacyURLs.contains(state.server) { state.server=Deployment.serverURL; try save() }
            var values=URLResourceValues(); values.isExcludedFromBackup=true; var directory=file.deletingLastPathComponent(); try directory.setResourceValues(values)
            migrateChats()
            startNetworkMonitoring()
            storedLegacyCount=(try? legacyAccount()?.state.messages.filter(\.visible).count) ?? 0
            if ProcessInfo.processInfo.arguments.contains("--storage-check") {
                try save()
                NSLog("STUPIDCHAT_STORAGE_CHECK_OK legacyMessages=%ld",legacyMessageCount)
            }
        } catch {
            NSLog("STUPIDCHAT_STORAGE_CHECK_FAILED %ld", (error as NSError).code)
            self.error="Не удалось открыть защищённое хранилище: \(error.localizedDescription)" }
    }
    func save() throws {
        guard !previewMode else { return }
        guard let key=storageKey else { throw URLError(.cannotDecodeContentData) }
        let data=try AES.GCM.seal(JSONEncoder().encode(state),using:key).combined!
        try data.write(to:file,options:[.atomic,.completeFileProtection])
    }
    func persist() { do { try save() } catch { self.error=error.localizedDescription } }
    private static func makeNetwork() -> URLSession {
        let config=URLSessionConfiguration.ephemeral
        config.waitsForConnectivity=false
        config.timeoutIntervalForRequest=30
        config.timeoutIntervalForResource=150
        return URLSession(configuration:config)
    }
    private static var network=makeNetwork()
    func request<T: Decodable>(_ path: String, body: Data? = nil, server: String? = nil, query: [URLQueryItem] = []) async throws -> T {
        guard !previewMode else { throw URLError(.notConnectedToInternet) }
        if server == nil { _ = try? await refreshEndpoint(force:path == "register") }
        guard let base=URL(string:server ?? state.server), ["https","http"].contains(base.scheme ?? ""), let host=base.host, base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { throw URLError(.badURL) }
        let octets=host.split(separator:".").compactMap { Int($0) }
        let ipv4=octets.count==4 && octets.allSatisfy { (0...255).contains($0) }
        let privateIPv4=ipv4 && (octets[0]==127 || octets[0]==10 || (octets[0]==192 && octets[1]==168) || (octets[0]==172 && (16...31).contains(octets[1])))
        let local=host=="localhost" || host=="[::1]" || host=="::1" || host.hasSuffix(".local") || privateIPv4
        guard base.scheme=="https" || local else { throw URLError(.appTransportSecurityRequiresSecureConnection) }
        var components=URLComponents(url:base.appendingPathComponent(path),resolvingAgainstBaseURL:false)!
        if !query.isEmpty {components.queryItems=query}
        var req=URLRequest(url:components.url!,cachePolicy:.reloadIgnoringLocalCacheData)
        if path.hasPrefix("inbox/") {
            req.setValue(UserDefaults.standard.bool(forKey:"pushEnabled") ? PushRegistration.token : "off",forHTTPHeaderField:"X-Push-Device")
        }
        if host.hasSuffix(".serveousercontent.com") {req.setValue("true",forHTTPHeaderField:"serveo-skip-browser-warning")}
        req.timeoutInterval=20
        req.httpMethod=body == nil ? "GET":"POST"; req.httpBody=body
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.setValue(relayAccessKey,forHTTPHeaderField:"X-Tiho-Access")
        if let account=state.account { req.setValue("Bearer \(account.token)",forHTTPHeaderField:"Authorization") }
        do {
            let (data,response)=try await Self.network.data(for:req)
            guard let response=response as? HTTPURLResponse else {throw URLError(.badServerResponse)}
            guard (200...299).contains(response.statusCode) else {
                if response.statusCode==401,state.username != nil,!path.hasPrefix("auth/") {authLocked=true;premium=nil;UserDefaults.standard.set(true,forKey:"authLocked")}
                let serverError=(try? JSONSerialization.jsonObject(with:data)) as? [String:String]
                let message=serverError?["error"] ?? (response.statusCode == 401 ? "Не подходит ключ доступа к серверу или токен аккаунта":"Сервер вернул HTTP \(response.statusCode)")
                throw NSError(domain:"stupidchat.relay",code:response.statusCode,userInfo:[NSLocalizedDescriptionKey:message])
            }
            let decoded=try JSONDecoder().decode(T.self,from:data)
            connection="Сервер доступен"; return decoded
        } catch {
            if server == nil && path != "register" {
                let previous=state.server
                if (try? await refreshEndpoint(force:true)) == true && state.server != previous {
                    return try await request(path,body:body,server:state.server,query:query)
                }
            }
            connection="Нет связи · повторим автоматически"; throw error
        }
    }
    @discardableResult func refreshEndpoint(force: Bool = false) async throws -> Bool {
        if let pending=endpointResolution {return try await pending.value}
        let task=Task { @MainActor in try await self.resolveEndpoint(force:force) }
        endpointResolution=task;defer {endpointResolution=nil}
        return try await task.value
    }
    private func resolveEndpoint(force: Bool) async throws -> Bool {
        guard !previewMode,!resolvingEndpoint,state.automaticEndpoint != false,
              let discovery=Deployment.discoveryURL,let key=Deployment.discoveryPublicKey,
              Date().timeIntervalSince(force ? lastForcedEndpointAttempt:lastEndpointAttempt) >= (force ? 15:60) else {return false}
        resolvingEndpoint=true
        if force {lastForcedEndpointAttempt=Date()} else {lastEndpointAttempt=Date()}
        defer {resolvingEndpoint=false}
        do {return try await fetchAndApplyEndpoint(discovery,key:key,probe:force)}
        catch {
            guard (force || state.lastEndpointIssuedAt == nil),let fallback=Deployment.discoveryFallbackURL else {throw error}
            return try await fetchAndApplyEndpoint(fallback,key:key,probe:true)
        }
    }
    private func fetchAndApplyEndpoint(_ discovery: URL,key: Data,probe: Bool) async throws -> Bool {
        var components=URLComponents(url:discovery,resolvingAgainstBaseURL:false)!
        components.queryItems=(components.queryItems ?? [])+[URLQueryItem(name:"v",value:String(Int(Date().timeIntervalSince1970/15)))]
        var req=URLRequest(url:components.url!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:8)
        req.setValue("no-cache",forHTTPHeaderField:"Cache-Control")
        req.setValue("application/vnd.github.raw+json",forHTTPHeaderField:"Accept")
        req.setValue("stupidchat",forHTTPHeaderField:"User-Agent")
        // No relay credential or account token is ever sent to either discovery host.
        let (data,response)=try await Self.network.data(for:req)
        guard let http=response as? HTTPURLResponse,http.statusCode == 200 else {
            throw NSError(domain:"stupidchat.discovery",code:(response as? HTTPURLResponse)?.statusCode ?? -1,userInfo:[NSLocalizedDescriptionKey:"Сервис адресов вернул HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"])
        }
        let signed=try EndpointDiscovery.verify(data,publicKey:key,lastIssuedAt:state.lastEndpointIssuedAt)
        lastDiscoveredURL=signed.url
        if probe || signed.url != state.server {
            if let account=state.account,!authLocked {let _: OK=try await request("session/\(account.id)",server:signed.url)}
            else {let _: OK=try await request("health",server:signed.url)}
        }
        if signed.url != state.server || signed.issuedAt != state.lastEndpointIssuedAt {
            let oldServer=state.server,oldTime=state.lastEndpointIssuedAt
            state.server=signed.url;state.lastEndpointIssuedAt=signed.issuedAt
            do {try save()} catch {state.server=oldServer;state.lastEndpointIssuedAt=oldTime;throw error}
        }
        return true
    }
    func changeServer(_ address: String) async {
        guard !busy else { return }; busy=true; defer {busy=false}
        let candidate=address.trimmingCharacters(in:.whitespacesAndNewlines)
        do {
            if let account=state.account,!authLocked {
                let _: OK=try await request("session/\(account.id)",server:candidate)
            } else { let _: OK=try await request("health",server:candidate) }
            let previous=state.server,previousAutomatic=state.automaticEndpoint
            state.server=candidate
            state.automaticEndpoint = candidate == Deployment.serverURL || Deployment.legacyURLs.contains(candidate) || candidate == lastDiscoveredURL
            do { try save() } catch { state.server=previous;state.automaticEndpoint=previousAutomatic;throw error }
        } catch { self.error="Не удалось подключиться к этому адресу. Используйте адрес того же сервера: \(error.localizedDescription)" }
    }
    struct OK: Decodable { let ok: Bool }
    func register() async {
        guard !busy else { return }; busy=true; defer {busy=false}
        do { if state.account == nil { state.account=try await request("register",body:Data("{}".utf8)); try save() } } catch { self.error="Сервер недоступен: \(error.localizedDescription)" }
    }
    func authenticate(username: String,password: String,signup: Bool,recoverLegacy: Bool = false) async -> Bool {
        guard !busy else {return false}
        if signup && state.account == nil {await register();if state.account == nil {return false}}
        busy=true;defer {busy=false}
        await finishBackgroundWork()
        do {
            let recoveryCandidate=recoverLegacy && !signup ? try legacyAccount():nil
            if recoverLegacy && !signup && recoveryCandidate==nil {
                throw NSError(domain:"recovery",code:1,userInfo:[NSLocalizedDescriptionKey:"На этом устройстве нет прежней переписки с отправленными сообщениями для восстановления. Войдите без восстановления."])
            }
            let name=username.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
            if let current=state.username,current != name,!authLocked {throw NSError(domain:"auth",code:1,userInfo:[NSLocalizedDescriptionKey:"Сначала выйдите из текущего аккаунта."])}
            var payload=["username":name,"password":password]
            if signup {
                guard let identity,let account=state.account else {throw URLError(.userAuthenticationRequired)}
                let plain=try JSONEncoder().encode(IdentityVault(identity:identity.rawRepresentation,name:state.profile.name,peer:state.peer))
                payload["vault"]=try await Task.detached {try PasswordVault.seal(plain,password:password)}.value
                payload["mailbox"]=account.id
            }
            let wasLegacy=state.username==nil && state.messages.contains(where:{$0.visible})
            var recoveredLegacy=false
            var reply: LoginReply=try await request(signup ? "auth/signup":"auth/login",body:JSONEncoder().encode(payload))
            if recoverLegacy,!signup,let legacy=recoveryCandidate,let old=legacy.state.account,old.id != reply.id {
                let plain=try JSONEncoder().encode(IdentityVault(identity:legacy.identity,name:legacy.state.profile.name,peer:legacy.state.peer))
                let replacement=try await Task.detached {try PasswordVault.seal(plain,password:password)}.value
                let recovery=["username":name,"password":password,"mailbox":old.id,"legacyToken":old.token,"vault":replacement]
                reply=try await request("auth/recover",body:JSONEncoder().encode(recovery))
                // Keep the recovered local state available to the normal account switch below.
                try saveAccountArchive(legacy)
                recoveredLegacy=true
            }
            let plain=try await Task.detached {try PasswordVault.open(reply.vault,password:password)}.value
            let vault=try JSONDecoder().decode(IdentityVault.self,from:plain)
            let restored=try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:vault.identity)
            let previousState=state
            let previousIdentity=identity
            let switched=state.account?.id != reply.id
            if switched,let identity,state.account != nil {
                try archiveLocalAccount(identity:identity.rawRepresentation)
            }
            var restoredState=state
            if switched {
                restoredState=try loadArchivedAccount(reply.id)?.state ?? State()
                restoredState.server=state.server;restoredState.relayAccessKey=state.relayAccessKey
                restoredState.automaticEndpoint=state.automaticEndpoint
                restoredState.lastEndpointIssuedAt=state.lastEndpointIssuedAt
                restoredState.accountProfileImported=true
            }
            let query:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"app.tiho.keys",kSecAttrAccount as String:"identity"]
            let result=SecItemUpdate(query as CFDictionary,[kSecValueData as String:vault.identity] as CFDictionary)
            guard result==errSecSuccess else {throw NSError(domain:"Keychain",code:Int(result))}
            state=restoredState
            state.account=Account(id:reply.id,token:reply.token);state.username=reply.username;premium=nil
            if switched && state.accountProfileHash==nil {
                state.profile.name=vault.name;state.peer=vault.peer
                state.accountProfileHash=try profileHash()
            }
            if signup || (switched && !state.messages.isEmpty) {state.accountProfileDirty=true;state.accountProfileImported=false}
            do {
                try save()
                if recoveredLegacy || (wasLegacy && previousState.account?.id==reply.id) {
                    try saveAccountArchive(LocalAccountArchive(state:state,identity:restored.rawRepresentation))
                }
            } catch {
                state=previousState
                if let previous=previousIdentity?.rawRepresentation {_ = SecItemUpdate(query as CFDictionary,[kSecValueData as String:previous] as CFDictionary)}
                throw error
            }
            storedLegacyCount=(try? legacyAccount()?.state.messages.filter(\.visible).count) ?? 0
            historyPieces=[:];historyDownloadID=nil
            migrateChats()
            identity=restored;directoryPublished=false;accountProfilePieces=[:];accountProfileDownloadID=nil;authLocked=false;UserDefaults.standard.set(false,forKey:"authLocked")
            await publishDirectoryIfNeeded()
            return true
        } catch {self.error="Не удалось войти. "+error.localizedDescription;return false}
    }
    func logout() async {
        guard !recording,voiceDraft==nil else {error="Сначала завершите или отмените голосовое сообщение.";return}
        guard !busy else {return}
        busy=true;defer {busy=false}
        await finishBackgroundWork()
        do {
            let _: OK=try await request("auth/logout",body:Data("{}".utf8))
            authLocked=true;premium=nil;UserDefaults.standard.set(true,forKey:"authLocked")
        } catch {self.error="Не удалось завершить сеанс. "+error.localizedDescription}
    }
    private func finishBackgroundWork() async {
        while polling {try? await Task.sleep(for:.milliseconds(100))}
        await outboxTask?.value
        await accountProfileTask?.value
        await historyTask?.value
    }
    private func archiveURL(_ id: String) -> URL {
        let name=SHA256.hash(data:Data(id.utf8)).map {String(format:"%02x",$0)}.joined()
        return file.deletingLastPathComponent().appendingPathComponent("account-"+name+".sealed")
    }
    private func archiveLocalAccount(identity: Data) throws {
        try saveAccountArchive(LocalAccountArchive(state:state,identity:identity))
    }
    private func saveAccountArchive(_ archive: LocalAccountArchive) throws {
        guard let key=storageKey,let account=archive.state.account else {throw URLError(.userAuthenticationRequired)}
        let plain=try JSONEncoder().encode(archive)
        let cipher=try AES.GCM.seal(plain,using:key).combined!
        try cipher.write(to:archiveURL(account.id),options:[.atomic,.completeFileProtection])
    }
    func legacyAccount() throws -> LocalAccountArchive? {
        var candidates=[LocalAccountArchive]()
        if state.username==nil,let identity,state.account != nil,state.messages.contains(where:{$0.visible && $0.mine && $0.delivery != "pending"}) {
            candidates.append(LocalAccountArchive(state:state,identity:identity.rawRepresentation))
        }
        guard let key=storageKey else {return candidates.first}
        for url in try FileManager.default.contentsOfDirectory(at:file.deletingLastPathComponent(),includingPropertiesForKeys:nil)
            where url.lastPathComponent.hasPrefix("account-") && url.pathExtension=="sealed" {
            let plain=try AES.GCM.open(AES.GCM.SealedBox(combined:Data(contentsOf:url)),using:key)
            let archive=try JSONDecoder().decode(LocalAccountArchive.self,from:plain)
            if archive.state.username==nil,archive.state.messages.contains(where:{$0.visible && $0.mine && $0.delivery != "pending"}) {candidates.append(archive)}
        }
        return candidates.max {a,b in a.state.messages.filter(\.visible).count < b.state.messages.filter(\.visible).count}
    }
    var legacyMessageCount: Int {storedLegacyCount}
    func publishDirectoryIfNeeded() async {
        guard !directoryPublished,let account=state.account,let identity,state.username != nil else {return}
        do {
            let _: OK=try await request("directory/\(account.id)",body:JSONEncoder().encode(["key":identity.publicKey.rawRepresentation.base64EncodedString()]))
            directoryPublished=true
        } catch { }
    }
    func findUser(_ tag: String) async -> Invite? {
        guard let account=state.account else {return nil}
        let name=tag.trimmingCharacters(in:.whitespacesAndNewlines).lowercased().replacingOccurrences(of:"@",with:"")
        guard name.range(of:"^[a-z0-9_]{3,32}$",options:.regularExpression) != nil else {error="Введите полный @логин";return nil}
        do {
            let user: Invite=try await request("lookup/\(name)",query:[URLQueryItem(name:"account",value:account.id)])
            guard user.id != account.id else {error="Это ваш аккаунт";return nil}
            return user
        } catch {self.error=error.localizedDescription;return nil}
    }
    private func loadArchivedAccount(_ id: String) throws -> LocalAccountArchive? {
        let url=archiveURL(id)
        guard FileManager.default.fileExists(atPath:url.path) else {return nil}
        guard let key=storageKey else {throw URLError(.userAuthenticationRequired)}
        let plain=try AES.GCM.open(AES.GCM.SealedBox(combined:Data(contentsOf:url)),using:key)
        return try JSONDecoder().decode(LocalAccountArchive.self,from:plain)
    }
    func accountProfileKey() throws -> SymmetricKey {try accountSyncKey("stupidchat-self-profile-v1")}
    func accountSyncKey(_ purpose: String) throws -> SymmetricKey {
        guard let identity,let account=state.account else {throw URLError(.userAuthenticationRequired)}
        return HKDF<SHA256>.deriveKey(inputKeyMaterial:SymmetricKey(data:identity.rawRepresentation),salt:Data(purpose.utf8),info:Data(account.id.utf8),outputByteCount:32)
    }
    var relayAccessKey: String {
        let custom=state.relayAccessKey?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? Deployment.accessKey:custom
    }
    var unreadCount: Int { activeMessages.filter { !$0.mine && $0.visible && $0.date > (state.lastReadAt ?? .distantPast) }.count }
    func markRead() { state.lastReadAt=Date();if let id=state.peer?.id {if state.lastReadByPeer==nil {state.lastReadByPeer=[:]};state.lastReadByPeer?[id]=state.lastReadAt};persist() }
    func archive(_ value: Bool) { state.archived=value;if let id=state.peer?.id {if state.archivedPeers==nil {state.archivedPeers=[]};if value {state.archivedPeers?.insert(id)} else {state.archivedPeers?.remove(id)}};persist() }
    var invitation: String {
        guard let account=state.account, let identity else { return "" }
        return (try? JSONEncoder().encode(Invite(id:account.id,key:identity.publicKey.rawRepresentation,name:state.profile.name,server:state.server)).base64EncodedString()) ?? ""
    }
    func addPeer(_ code: String) {
        do {
            guard let data=Data(base64Encoded:code.trimmingCharacters(in:.whitespacesAndNewlines)) else { throw URLError(.cannotDecodeContentData) }
            let peer=try JSONDecoder().decode(Invite.self,from:data)
            _ = try Curve25519.KeyAgreement.PublicKey(rawRepresentation:peer.key)
            guard peer.id != state.account?.id else { throw URLError(.badURL) }
            try rememberPeer(peer);selectPeer(peer.id);try save();Task {await publishProfileIfNeeded()}
        } catch { self.error="Не удалось добавить контакт. \(error.localizedDescription)" }
    }
    func sharedKey(for contact: Invite? = nil) throws -> SymmetricKey {
        guard let identity, let peer=contact ?? state.peer, let account=state.account else { throw URLError(.userAuthenticationRequired) }
        let secret=try identity.sharedSecretFromKeyAgreement(with:Curve25519.KeyAgreement.PublicKey(rawRepresentation:peer.key))
        let context=[account.id,peer.id].sorted().joined(separator:":")
        return secret.hkdfDerivedSymmetricKey(using:SHA256.self,salt:Data("Tiho-v1".utf8),sharedInfo:Data(context.utf8),outputByteCount:32)
    }
    var fingerprint: String {
        guard let identity, let peer=state.peer else { return "" }
        guard let account=state.account else {return ""}
        let keys=[account.id+":"+identity.publicKey.rawRepresentation.base64EncodedString(),peer.id+":"+peer.key.base64EncodedString()].sorted().joined(separator:"|")
        return SHA256.hash(data:Data(keys.utf8)).map { String(format:"%02x",$0) }.joined()
    }
    @discardableResult func send(text: String = "", kind: String = "text", data: Data? = nil, target: String? = nil, replyTo: String? = nil,expectedPeerID: String? = nil) async -> Bool {
        guard !busy,!previewMode,let peer=state.peer else {return false}
        guard expectedPeerID==nil || peer.id==expectedPeerID else {error="Выбран другой чат. Сообщение не отправлено.";return false}
        do {
            let obsolete = kind == "profile" ? pendingProfileIDs : []
            guard (state.outbox?.filter { !obsolete.contains($0.id) }.count ?? 0)<50 else {throw NSError(domain:"stupidchat",code:1,userInfo:[NSLocalizedDescriptionKey:"Сначала дождитесь отправки сообщений из очереди"])}
            if let data,data.count>18*1024*1024 {throw NSError(domain:"Вложение больше 18 МБ",code:1)}
            var message=Message(text:text,kind:kind,data:data,target:target,replyTo:replyTo,chatID:peer.id)
            if let target {
                guard let original=activeMessages.first(where:{$0.id==target}),original.mine,original.visible,
                      kind=="delete" || (kind=="edit" && original.kind=="text" && !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty) else {return false}
            }
            // Ordinary text must never carry profile images or a banner.
            if kind == "profile" {var profile=state.profile;profile.username=state.username;message.profile=profile}
            let plain=try JSONEncoder().encode(message)
            guard plain.count<=20*1024*1024 else {throw NSError(domain:"Сообщение больше 20 МБ",code:1)}
            let body=try ChaChaPoly.seal(plain,using:sharedKey(),authenticating:Data(message.id.utf8)).combined.base64EncodedString()
            let original=state
            if !obsolete.isEmpty {
                state.outbox?.removeAll {obsolete.contains($0.id)}
                state.messages.removeAll {obsolete.contains($0.id)}
            }
            message.profile=nil;message.delivery="pending"
            if target != nil { applyChange(message) } else {state.messages.append(message)}
            if state.outbox == nil {state.outbox=[]}
            state.outbox?.append(PendingEnvelope(recipient:peer.id,envelope:Envelope(id:message.id,body:body),silent:target != nil || kind=="profile",pieceSize:kind=="profile" ? 8192:nil))
            do {try save()} catch {state=original;throw error}
            Task {await flushOutbox()}
            return true
        } catch {self.error="Не удалось подготовить сообщение. \(error.localizedDescription)";return false}
    }
    func toggleStar(_ id: String) {
        let original=state
        if state.starred == nil {state.starred=[]}
        if state.starred?.contains(id) == true {state.starred?.remove(id)} else {state.starred?.insert(id)}
        do {try save()} catch {state=original;self.error=error.localizedDescription}
    }
    func applyChange(_ event: Message) {
        guard let target=event.target, event.kind=="edit" || event.kind=="delete" else {return}
        guard let index=state.messages.firstIndex(where:{$0.id==target && ($0.chatID ?? state.peer?.id)==(event.chatID ?? state.peer?.id)}) else {
            let changeKey=(event.chatID ?? state.peer?.id ?? "")+":"+target
            if let previous=state.pendingChanges?[changeKey] ?? state.pendingChanges?[target],previous.kind=="delete" || (event.kind=="edit" && previous.date>=event.date) {return}
            if state.pendingChanges == nil {state.pendingChanges=[:]}
            state.pendingChanges?[changeKey]=event
            return
        }
        let original=state.messages[index]
        guard original.mine==event.mine,original.visible else {return}
        if event.kind=="delete" {
            state.messages[index].deleted=true
            state.messages[index].text=""
            state.messages[index].data=nil
        } else if original.kind=="text",event.date >= (original.edited ?? .distantPast) {
            state.messages[index].text=event.text
            state.messages[index].edited=event.date
        }
    }
    func flushOutbox() async {
        if let running=outboxTask {await running.value;return}
        let task=Task { @MainActor in await self.deliverPending() }
        outboxTask=task;defer {outboxTask=nil}
        await task.value
    }
    private func deliverPending() async {
        guard !previewMode,!busy,!authLocked,Date()>=nextSendAttempt else {return}
        // Re-evaluate priority after every piece, so text can pass a large profile upload.
        while !authLocked,!busy,let pending=state.outbox?.min(by:{$0.envelope.body.count<$1.envelope.body.count}) {
            do {
                let quiet = pending.silent == true || state.messages.contains {$0.id == pending.id && $0.kind == "profile"}
                let options = quiet ? [URLQueryItem(name:"silent",value:"1")] : []
                let complete: Bool
                let size=pending.pieceSize ?? 32768
                if pending.envelope.body.utf8.count<=size {
                    let _: OK=try await request("send/\(pending.recipient)",body:JSONEncoder().encode(pending.envelope),query:options);complete=true
                } else {
                    let bytes=Array(pending.envelope.body.utf8),total=(bytes.count+size-1)/size
                    let index=min(pending.nextPiece,total-1)
                    let start=index*size,end=min(start+size,bytes.count)
                    let piece=CipherPiece(id:pending.id,index:index,total:total,body:String(decoding:bytes[start..<end],as:UTF8.self))
                    let result: ChunkReply=try await request("chunk/\(pending.recipient)",body:JSONEncoder().encode(piece),query:options);complete=result.complete
                    if !complete,let index=state.outbox?.firstIndex(where:{$0.id==pending.id}) {state.outbox?[index].nextPiece = pending.nextPiece+1 < total ? pending.nextPiece+1:0}
                }
                if complete {
                    state.outbox?.removeAll {$0.id==pending.id}
                    if let index=state.messages.firstIndex(where:{$0.id==pending.id && $0.chatID==pending.recipient && $0.mine}) {state.messages[index].delivery=nil}
                }
                try save();retryCount=0;nextSendAttempt = .distantPast
            } catch {
                retryCount+=1;nextSendAttempt=Date().addingTimeInterval(min(30,pow(2,Double(min(retryCount,4)))))
                connection="Сообщение в очереди · повторим автоматически"
                try? save();return
            }
        }
    }
    private var pendingProfileIDs: Set<String> {
        Set(activeMessages.filter {$0.kind=="profile" && $0.delivery=="pending"}.map(\.id))
    }
    var profileUploadProgress: Double? {
        let profileIDs=Set(activeMessages.filter {$0.kind == "profile"}.map(\.id))
        guard let pending=state.outbox?.last(where:{profileIDs.contains($0.id)}) else {return nil}
        let size=pending.pieceSize ?? 32768
        let count=max(1,(pending.envelope.body.utf8.count+size-1)/size)
        return Double(pending.nextPiece)/Double(count)
    }
    func publishProfileIfNeeded(force: Bool = false) async {
        guard !previewMode,!publishingProfile,state.peer != nil else {return}
        let refresh = state.profileTransferVersion != 2 || Date().timeIntervalSince(state.profilePublishedAt ?? .distantPast) > 86400
        if !force && !refresh && checkedProfile == state.profile {return}
        publishingProfile=true;defer {publishingProfile=false}
        state.profile.avatar=Self.optimizedImage(state.profile.avatar,maxDimension:320,targetBytes:128*1024,preserveGIF:true)
        state.profile.banner=Self.optimizedImage(state.profile.banner,maxDimension:960,targetBytes:192*1024,preserveGIF:false)
        let encoder=JSONEncoder();encoder.outputFormatting = .sortedKeys
        guard let data=try? encoder.encode(state.profile) else {return}
        let hash=SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
        if !refresh && hash==state.lastProfileHash && !pendingProfileIDs.isEmpty {
            checkedProfile=state.profile
            Task { await flushOutbox() }; return
        }
        guard refresh || force || hash != state.lastProfileHash else {checkedProfile=state.profile;return}
        let snapshot=state.profile
        if await send(kind:"profile") {state.lastProfileHash=hash;checkedProfile=snapshot;state.profilePublishedAt=Date();state.profileTransferVersion=2;persist()}
    }
    static func optimizedImage(_ data: Data?,maxDimension: CGFloat,targetBytes: Int,preserveGIF: Bool) -> Data? {
        guard let data else {return nil}
        if preserveGIF && String(data:data.prefix(3),encoding:.ascii)=="GIF" {return data}
        guard let image=UIImage(data:data) else {return data}
        let longest=max(image.size.width,image.size.height)
        if longest<=maxDimension && data.count<=targetBytes {return data}
        let ratio=min(1,maxDimension/longest),size=CGSize(width:image.size.width*ratio,height:image.size.height*ratio)
        let format=UIGraphicsImageRendererFormat();format.scale=1;format.opaque=true
        return UIGraphicsImageRenderer(size:size,format:format).image {_ in image.draw(in:CGRect(origin:.zero,size:size))}.jpegData(compressionQuality:0.72) ?? data
    }
    func poll() async {
        guard !previewMode,!busy,!authLocked,!polling else {return}
        polling=true;defer {polling=false}
        scheduleAccountProfileSync()
        await publishDirectoryIfNeeded()
        await publishProfileIfNeeded()
        Task {await flushOutbox()}
        guard let account=state.account else {
            do {
                if let account=state.account,!authLocked {let _: OK=try await request("session/\(account.id)")}
                else {let _: OK=try await request("health")}
            } catch {connection="Нет связи · повторим автоматически"}
            return
        }
        do {
            let inbox: Inbox=try await request("inbox/\(account.id)",query:[URLQueryItem(name:"small",value:"1"),URLQueryItem(name:"chunked",value:"1"),URLQueryItem(name:"mirror",value:"1"),URLQueryItem(name:"peer",value:state.peer?.id ?? "")])
            peerOnline=inbox.peerOnline
            if inbox.messages.isEmpty {return}
            var ids=[String](),changed=false
            var downloadedLarge=false
            for envelope in inbox.messages {
                var body=envelope.body
                if let count=envelope.parts {
                    if downloadedLarge {continue}
                    downloadedLarge=true
                    guard (1...3584).contains(count) else {continue}
                    var pieces=downloads[envelope.id] ?? [:]
                    let missing=(0..<count).filter {pieces[$0]==nil}.prefix(4)
                    let fetched=await withTaskGroup(of:(Int,String?).self) {group in
                        for index in missing {
                            group.addTask { @MainActor in
                                let part: DownloadPiece?=try? await self.request("piece/\(account.id)",query:[URLQueryItem(name:"small",value:"1"),URLQueryItem(name:"message",value:envelope.id),URLQueryItem(name:"index",value:String(index))])
                                return (index,part?.body)
                            }
                        }
                        var result=[Int:String]();for await (index,text) in group {if let text {result[index]=text}};return result
                    }
                    pieces.merge(fetched) {_,new in new};downloads[envelope.id]=pieces;attachmentProgress=Double(pieces.count)/Double(count)
                    if pieces.count != count {continue}
                    body=(0..<count).compactMap {pieces[$0]}.joined()
                }
                guard let data=Data(base64Encoded:body) else {continue}
                var decoded: (Message,Invite)?
                var candidates=allPeers
                if let sender=(envelope.outgoing == true ? envelope.outgoingTo:envelope.sender),!candidates.contains(where:{$0.id==sender.id}) {
                    if let _=try? validatePeerKey(sender) {candidates.append(sender)}
                }
                for contact in candidates {
                    guard let key=try? sharedKey(for:contact),
                          let plain=try? ChaChaPoly.open(ChaChaPoly.SealedBox(combined:data),using:key,authenticating:Data(envelope.id.utf8)),
                          let message=try? JSONDecoder().decode(Message.self,from:plain),message.id==envelope.id else {continue}
                    decoded=(message,contact);break
                }
                guard let (message,contact)=decoded else {continue}
                if !allPeers.contains(where:{$0.id==contact.id}) {try rememberPeer(contact);if state.peer==nil {_ = selectPeer(contact.id)}}
                receive(message,from:contact,outgoing:envelope.outgoing == true)
                ids.append(envelope.id);downloads.removeValue(forKey:envelope.id);attachmentProgress=downloads.isEmpty ? nil:attachmentProgress;changed=true
            }
            if changed {state.messages.sort {$0.date<$1.date}}
            if !ids.isEmpty {try save();let _: OK=try await request("ack/\(account.id)",body:JSONEncoder().encode(["ids":ids]))}
        } catch {peerOnline=nil;connection="Нет связи · повторим автоматически"}
    }
    func toggleRecording() async {
        if recording {
            recorder?.stop(); recording=false
            if let url=recorder?.url, let data=try? Data(contentsOf:url) { try? FileManager.default.removeItem(at:url); voiceDraft=data;voiceDraftPeer=state.peer?.id;voiceTranscript="" }
            return
        }
        let allowed=await AVAudioApplication.requestRecordPermission()
        guard allowed else { error="Разрешите доступ к микрофону в Настройках"; return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker])
            try AVAudioSession.sharedInstance().setActive(true)
            recorder=try AVAudioRecorder(url:URL.temporaryDirectory.appendingPathComponent("voice.m4a"),settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:24000,AVEncoderBitRateKey:64000,AVNumberOfChannelsKey:1,AVEncoderAudioQualityKey:AVAudioQuality.high.rawValue])
            recorder?.record(forDuration:120); recording=true
        } catch { self.error=error.localizedDescription }
    }
    func play(_ data: Data) { do { player=try AVAudioPlayer(data:data); player?.play() } catch { self.error=error.localizedDescription } }
}

extension Chat {
    var allPeers: [Invite] {
        var result=state.contacts ?? []
        if let peer=state.peer,!result.contains(where:{$0.id==peer.id}) {result.append(peer)}
        return result.sorted {$0.id < $1.id}
    }
    struct ContactTags:Decodable {let tags:[String:String]}
    func resolveContactTags() async {
        guard let account=state.account else {return}
        let ids=allPeers.filter {state.remoteProfiles?[$0.id]?.username == nil}.map(\.id)
        guard !ids.isEmpty else {return}
        do {let reply:ContactTags=try await request("contacttags/"+account.id,body:JSONEncoder().encode(["ids":ids]))
            for (id,username) in reply.tags {if state.remoteProfiles==nil {state.remoteProfiles=[:]};var profile=state.remoteProfiles?[id] ?? Profile();profile.username=username;state.remoteProfiles?[id]=profile;if state.peer?.id==id {state.remoteProfile.username=username}}
            persist()
        } catch { /* Older servers keep existing profile display until upgraded. */ }
    }
    var ownProfile:Profile {state.profile.displayed(fallback:state.username.map {"@"+$0} ?? "Пользователь")}
    var activeMessages: [Message] {messages(for:state.peer?.id)}
    func messages(for id: String?) -> [Message] {
        guard let id else {return []}
        return state.messages.filter {($0.chatID ?? state.peer?.id)==id}
    }
    func profile(for peer: Invite) -> Profile {
        (state.peer?.id==peer.id ? state.remoteProfile:(state.remoteProfiles?[peer.id] ?? Profile(name:peer.name))).displayed(fallback:peer.name)
    }
    func unread(for peer: Invite) -> Int {
        messages(for:peer.id).filter {!$0.mine && $0.visible && $0.date > (state.lastReadByPeer?[peer.id] ?? .distantPast)}.count
    }
    func migrateChats() {
        if state.contacts==nil {state.contacts=[]}
        if let peer=state.peer,!state.contacts!.contains(where:{$0.id==peer.id}) {state.contacts?.append(peer)}
        for index in state.messages.indices where state.messages[index].chatID==nil {
            state.messages[index].chatID=state.peer?.id ?? "__unassigned__"
        }
        if state.remoteProfiles==nil {state.remoteProfiles=[:]}
        if state.remoteProfileDates==nil {state.remoteProfileDates=[:]}
        if state.lastReadByPeer==nil {state.lastReadByPeer=[:]}
        if state.archivedPeers==nil {state.archivedPeers=[]}
        if let changes=state.pendingChanges {
            var migrated=[String:Message]()
            for (_,var event) in changes {event.chatID=event.chatID ?? state.peer?.id ?? "__unassigned__";if let target=event.target {migrated[event.chatID!+":"+target]=event}}
            state.pendingChanges=migrated
        }
        if let peer=state.peer {
            state.remoteProfiles?[peer.id]=state.remoteProfile
            if let date=state.remoteProfileDate {state.remoteProfileDates?[peer.id]=date}
            if let date=state.lastReadAt {state.lastReadByPeer?[peer.id]=date}
            if state.archived==true {state.archivedPeers?.insert(peer.id)}
        }
    }
    func validatePeerKey(_ peer: Invite) throws {
        let publicKey=try Curve25519.KeyAgreement.PublicKey(rawRepresentation:peer.key)
        let probe=try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:Data(repeating:1,count:32))
        _ = try probe.sharedSecretFromKeyAgreement(with:publicKey)
    }
    func rememberPeer(_ peer: Invite) throws {
        guard peer.id != state.account?.id,peer.id.range(of:"^[A-Za-z0-9_-]{16,128}$",options:.regularExpression) != nil else {throw URLError(.badURL)}
        try validatePeerKey(peer)
        if let known=allPeers.first(where:{$0.id==peer.id}) {
            guard known.key==peer.key else {throw NSError(domain:"security",code:1,userInfo:[NSLocalizedDescriptionKey:"Ключ контакта изменился. Контакт не заменён. Сверьте код безопасности с собеседником."])}
            return
        }
        guard allPeers.count<256 else {throw NSError(domain:"contacts",code:1,userInfo:[NSLocalizedDescriptionKey:"Достигнут предел 256 контактов."])}
        migrateChats();state.contacts?.append(peer)
    }
    @discardableResult func selectPeer(_ id: String) -> Bool {
        guard !recording,voiceDraft==nil else {error="Сначала завершите или отмените голосовое сообщение.";return false}
        guard let peer=allPeers.first(where:{$0.id==id}) else {return false}
        migrateChats()
        guard state.peer?.id != id else {return true}
        state.peer=peer
        state.remoteProfile=state.remoteProfiles?[id] ?? Profile(name:peer.name)
        state.remoteProfileDate=state.remoteProfileDates?[id]
        state.lastReadAt=state.lastReadByPeer?[id]
        state.archived=state.archivedPeers?.contains(id) == true
        state.lastProfileHash=nil;state.profilePublishedAt=nil;checkedProfile=nil;peerOnline=nil
        persist();return true
    }
    func receive(_ incoming: Message,from peer: Invite,outgoing:Bool = false) {
        var message=incoming;message.mine=outgoing;message.chatID=peer.id;message.delivery=nil
        if !outgoing,let profile=message.profile,message.date >= (state.remoteProfileDates?[peer.id] ?? .distantPast) {
            if state.remoteProfiles==nil {state.remoteProfiles=[:]};if state.remoteProfileDates==nil {state.remoteProfileDates=[:]}
            state.remoteProfiles?[peer.id]=profile;state.remoteProfileDates?[peer.id]=message.date
            if state.peer?.id==peer.id {state.remoteProfile=profile;state.remoteProfileDate=message.date}
        }
        message.profile=nil
        if message.kind=="edit" || message.kind=="delete" {applyChange(message)}
        else if !state.messages.contains(where:{$0.id==message.id && $0.chatID==peer.id}) {
            state.messages.append(message)
            if let change=state.pendingChanges?.removeValue(forKey:peer.id+":"+message.id) ?? state.pendingChanges?.removeValue(forKey:message.id) {
                if (change.chatID ?? peer.id)==peer.id {applyChange(change)}
            }
        }
    }
}

extension Chat {
    func discardVoiceDraft() {transcriptionID=UUID();speechTask?.cancel();speechTask=nil;voiceDraft=nil;voiceDraftPeer=nil;voiceTranscript=""}
    func transcribeVoiceDraft() async {
        guard let data=voiceDraft else {return}
        let permission=await withCheckedContinuation {continuation in SFSpeechRecognizer.requestAuthorization {continuation.resume(returning:$0)}}
        guard permission == .authorized,let recognizer=SFSpeechRecognizer(locale:Locale(identifier:"ru-RU")),recognizer.supportsOnDeviceRecognition else {error="Локальная расшифровка русского языка недоступна на этом устройстве. Аудио не отправлено внешнему сервису.";return}
        do {
            let url=URL.temporaryDirectory.appendingPathComponent(UUID().uuidString+".m4a")
            try data.write(to:url,options:[.atomic,.completeFileProtection])
            let generation=UUID();transcriptionID=generation;speechTask?.cancel()
            let request=SFSpeechURLRecognitionRequest(url:url);request.requiresOnDeviceRecognition=true
            speechTask=recognizer.recognitionTask(with:request) { [weak self] result,failure in
                Task { @MainActor in
                    guard self?.transcriptionID==generation else {try? FileManager.default.removeItem(at:url);return}
                    if let result {self?.voiceTranscript=result.bestTranscription.formattedString}
                    if result?.isFinal==true || failure != nil {try? FileManager.default.removeItem(at:url);self?.speechTask=nil}
                    if failure != nil {self?.error="Не удалось расшифровать на устройстве. Аудио не отправлено внешнему сервису."}
                }
            }
        } catch {self.error=error.localizedDescription}
    }
}

extension Chat {
    private func startNetworkMonitoring() {
        guard pathMonitor==nil else {return}
        let monitor=NWPathMonitor();pathMonitor=monitor
        monitor.pathUpdateHandler={ [weak self] path in
            Task { @MainActor in
                guard let self else {return}
                if !self.sawNetworkPath {self.sawNetworkPath=true;return}
                guard path.status == .satisfied,!self.state.server.contains("127.0.0.1"),!self.state.server.contains("localhost") else {return}
                Self.network.invalidateAndCancel();Self.network=Self.makeNetwork()
                self.nextSendAttempt = .distantPast
                _ = try? await self.refreshEndpoint(force:true)
                await self.flushOutbox();await self.poll()
            }
        }
        monitor.start(queue:DispatchQueue(label:"stupidchat.network-path"))
    }
}
