import XCTest
import CryptoKit
@testable import StupidChat

@MainActor final class UpgradeTests: XCTestCase {
    func testSignupLogoutAndLoginPreserveAddress() async throws {
        let chat=Chat(),original=Chat().state
        defer {
            chat.state=original;chat.persist()
            UserDefaults.standard.set(false,forKey:"authLocked")
        }
        chat.state=State();chat.state.server="http://127.0.0.1:18788"
        chat.state.automaticEndpoint=false;chat.state.relayAccessKey="upgrade-test"
        let name="u_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(20)
        let created=await chat.authenticate(username:name,password:"correct-password-123",signup:true)
        XCTAssertTrue(created,chat.error)
        let address=try XCTUnwrap(chat.state.account?.id)
        let before=try JSONDecoder().decode(Invite.self,from:XCTUnwrap(Data(base64Encoded:chat.invitation)))
        await chat.logout()
        XCTAssertTrue(chat.authLocked)
        let logged=await chat.authenticate(username:name,password:"correct-password-123",signup:false)
        XCTAssertTrue(logged,chat.error)
        XCTAssertFalse(chat.authLocked)
        XCTAssertEqual(chat.state.account?.id,address)
        let after=try JSONDecoder().decode(Invite.self,from:XCTUnwrap(Data(base64Encoded:chat.invitation)))
        XCTAssertEqual(after.key,before.key)
        XCTAssertEqual(after.id,before.id)
    }
    func testProfileSyncAcrossTwoLogins() async throws {
        let first=Chat(),original=Chat().state
        defer {first.state=original;first.persist();UserDefaults.standard.set(false,forKey:"authLocked")}
        first.state=State();first.state.server="http://127.0.0.1:18788"
        first.state.automaticEndpoint=false;first.state.relayAccessKey="upgrade-test"
        let name="p_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(20)
        let created=await first.authenticate(username:name,password:"correct-password-123",signup:true)
        XCTAssertTrue(created,first.error)
        first.state.profile=Profile(name:"Shared profile",bio:"Same account",avatar:Data(repeating:1,count:12000),banner:Data(repeating:2,count:16000))
        first.accountProfileChanged()
        await first.syncAccountProfile()
        XCTAssertFalse(first.state.accountProfileDirty ?? true)
        let second=Chat()
        second.state=State();second.state.server=first.state.server
        second.state.automaticEndpoint=false;second.state.relayAccessKey="upgrade-test"
        let separate=await second.authenticate(username:"other_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(20),password:"correct-password-123",signup:true)
        XCTAssertTrue(separate,second.error)
        let previousAddress=second.state.account?.id
        await second.logout()
        let logged=await second.authenticate(username:name,password:"correct-password-123",signup:false)
        XCTAssertTrue(logged,second.error)
        XCTAssertNotEqual(second.state.account?.id,previousAddress)
        // Simulate the root view reacting to the restored name.
        second.accountProfileChanged()
        XCTAssertTrue(second.state.accountProfileDirty != true)
        for _ in 0..<8 {await second.syncAccountProfile();if second.state.profile==first.state.profile {break}}
        XCTAssertEqual(second.state.profile,first.state.profile)
        second.state.profile.name="Edited on Mac"
        second.accountProfileChanged()
        await second.syncAccountProfile()
        for _ in 0..<8 {await first.syncAccountProfile();if first.state.profile==second.state.profile {break}}
        XCTAssertEqual(first.state.profile,second.state.profile)
        XCTAssertEqual(first.state.account?.id,second.state.account?.id)
    }
    func testLegacyMailboxBindsToRegisteredLogin() async throws {
        let legacy=Chat(),original=Chat().state
        defer {legacy.state=original;legacy.persist();UserDefaults.standard.set(false,forKey:"authLocked")}
        legacy.state=State();legacy.state.server="http://127.0.0.1:18788"
        legacy.state.automaticEndpoint=false;legacy.state.relayAccessKey="upgrade-test"
        await legacy.register()
        let oldAddress=try XCTUnwrap(legacy.state.account?.id)
        legacy.state.messages=[Message(text:"Прежняя переписка")]
        try legacy.save()
        let registered=Chat()
        registered.state=State();registered.state.server=legacy.state.server
        registered.state.automaticEndpoint=false;registered.state.relayAccessKey="upgrade-test"
        let name="r_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(20)
        let created=await registered.authenticate(username:name,password:"correct-password-123",signup:true)
        XCTAssertTrue(created,registered.error)
        XCTAssertNotEqual(registered.state.account?.id,oldAddress)
        let recovered=await legacy.authenticate(username:name,password:"correct-password-123",signup:false,recoverLegacy:true)
        XCTAssertTrue(recovered,legacy.error)
        XCTAssertEqual(legacy.state.account?.id,oldAddress)
        XCTAssertEqual(legacy.state.messages.first?.text,"Прежняя переписка")
        XCTAssertEqual(legacy.state.username,name.lowercased())
        XCTAssertEqual(legacy.legacyMessageCount,0)
        let subsequent=await legacy.authenticate(username:name,password:"correct-password-123",signup:false)
        XCTAssertTrue(subsequent,legacy.error)
        XCTAssertEqual(legacy.state.account?.id,oldAddress)
    }
    func testHistorySyncMergeEditsDeletionAndAttachments() async throws {
        let first=Chat(),original=Chat().state
        defer {first.state=original;first.persist();UserDefaults.standard.set(false,forKey:"authLocked")}
        first.state=State();first.state.server="http://127.0.0.1:18788"
        first.state.automaticEndpoint=false;first.state.relayAccessKey="upgrade-test"
        let name="h_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(20)
        let created=await first.authenticate(username:name,password:"correct-password-123",signup:true)
        XCTAssertTrue(created,first.error)
        let message=Message(text:"Recovered",data:Data(repeating:7,count:24000))
        first.state.messages=[message]
        for _ in 0..<8 {await first.syncAccountHistory();if first.state.historyUpload==nil {break}}
        XCTAssertNotNil(first.state.historyHash)
        let second=Chat();second.state=State();second.state.server=first.state.server
        second.state.automaticEndpoint=false;second.state.relayAccessKey="upgrade-test"
        let logged=await second.authenticate(username:name,password:"correct-password-123",signup:false)
        XCTAssertTrue(logged,second.error)
        for _ in 0..<8 {await second.syncAccountHistory();if !second.state.messages.isEmpty {break}}
        XCTAssertEqual(second.state.messages.first?.data,message.data)
        second.state.messages[0].text="Edited on Mac";second.state.messages[0].edited=Date().addingTimeInterval(1)
        first.state.messages.append(Message(text:"New on phone"))
        await second.syncAccountHistory()
        for _ in 0..<8 {await first.syncAccountHistory()}
        XCTAssertEqual(first.state.messages.first(where:{$0.id==message.id})?.text,"Edited on Mac")
        for _ in 0..<8 {await second.syncAccountHistory()}
        XCTAssertEqual(second.state.messages.count,2)
        second.state.messages[0].deleted=true
        await second.syncAccountHistory()
        for _ in 0..<8 {await first.syncAccountHistory()}
        XCTAssertEqual(first.state.messages.filter {$0.deleted==true}.count,1)
    }
    func testRecoveryRejectsDeviceWithoutVisibleHistory() async throws {
        let chat=Chat(),original=Chat().state
        defer {chat.state=original;chat.persist();UserDefaults.standard.set(false,forKey:"authLocked")}
        chat.state=State();chat.state.server="http://127.0.0.1:18788"
        chat.state.automaticEndpoint=false;chat.state.relayAccessKey="upgrade-test"
        await chat.register()
        chat.state.messages=[Message(kind:"profile"),Message(text:"Only received",mine:false),Message(text:"Never sent",delivery:"pending")]
        // Every archive left by these tests is already bound to a login.
        XCTAssertNil(try chat.legacyAccount())
        let before=chat.state.account?.id
        let success=await chat.authenticate(username:"does_not_exist",password:"correct-password-123",signup:false,recoverLegacy:true)
        XCTAssertFalse(success)
        XCTAssertTrue(chat.error.contains("нет прежней переписки"),chat.error)
        XCTAssertEqual(chat.state.account?.id,before)
    }
    func testMultipleChatsKeepKeysAuthorsAndHistorySeparate() async throws {
        let alice=Chat(),bob=Chat(),carol=Chat(),original=Chat().state
        defer {alice.state=original;alice.persist();UserDefaults.standard.set(false,forKey:"authLocked")}
        var names=[String]()
        for chat in [alice,bob,carol] {
            chat.state=State();chat.state.server="http://127.0.0.1:18788";chat.state.automaticEndpoint=false;chat.state.relayAccessKey="upgrade-test"
            let name="multi_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(16);names.append(name)
            let created=await chat.authenticate(username:name,password:"correct-password-123",signup:true)
            XCTAssertTrue(created,chat.error)
        }
        func invite(_ chat: Chat) throws -> Invite {try JSONDecoder().decode(Invite.self,from:XCTUnwrap(Data(base64Encoded:chat.invitation)))}
        let a=try invite(alice),b=try invite(bob),c=try invite(carol)
        alice.addPeer(bob.invitation);alice.addPeer(carol.invitation);bob.addPeer(alice.invitation);carol.addPeer(alice.invitation)
        XCTAssertEqual(alice.allPeers.count,2)
        XCTAssertNotEqual(try alice.sharedKey(for:b).withUnsafeBytes {Data($0)},try alice.sharedKey(for:c).withUnsafeBytes {Data($0)})
        let plain=Data("Только для Боба".utf8),sealed=try ChaChaPoly.seal(plain,using:alice.sharedKey(for:b),authenticating:Data("proof".utf8))
        XCTAssertThrowsError(try ChaChaPoly.open(sealed,using:alice.sharedKey(for:c),authenticating:Data("proof".utf8)))
        alice.selectPeer(b.id)
        XCTAssertEqual(alice.fingerprint,bob.fingerprint)
        let sent=await alice.send(text:"Alice → Bob");XCTAssertTrue(sent);await alice.flushOutbox();await bob.poll()
        XCTAssertTrue(bob.activeMessages.contains {$0.text=="Alice → Bob"})
        alice.selectPeer(c.id)
        XCTAssertEqual(alice.fingerprint,carol.fingerprint);XCTAssertNotEqual(alice.fingerprint,bob.fingerprint)
        let beforeQueue=alice.state.outbox?.count ?? 0
        let prevented=await alice.send(text:"Wrong chat blocked",expectedPeerID:b.id)
        XCTAssertFalse(prevented);XCTAssertEqual(alice.state.outbox?.count ?? 0,beforeQueue)
        XCTAssertFalse(alice.activeMessages.contains {$0.text=="Alice → Bob"})
        let response=await bob.send(text:"Bob → Alice");XCTAssertTrue(response);await bob.flushOutbox();await alice.poll()
        XCTAssertFalse(alice.activeMessages.contains {$0.text=="Bob → Alice"})
        XCTAssertTrue(alice.messages(for:b.id).contains {$0.text=="Bob → Alice"})
        let originalID=try XCTUnwrap(alice.messages(for:b.id).first(where:{$0.mine && $0.visible})?.id)
        alice.receive(Message(text:"Forged edit",kind:"edit",mine:true,target:originalID,chatID:c.id),from:b)
        XCTAssertEqual(alice.messages(for:b.id).first(where:{$0.id==originalID})?.text,"Alice → Bob")
        let carolMessage=Message(text:"Private Carol message",mine:false,chatID:c.id)
        alice.state.messages.append(carolMessage)
        alice.receive(Message(kind:"delete",mine:true,target:carolMessage.id,chatID:c.id),from:b)
        XCTAssertTrue(alice.messages(for:c.id).first(where:{$0.id==carolMessage.id})?.visible == true)
        let changed=Invite(id:b.id,key:Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,name:b.name)
        XCTAssertThrowsError(try alice.rememberPeer(Invite(id:String(repeating:"z",count:32),key:Data(repeating:0,count:32),name:"Invalid")))
        XCTAssertThrowsError(try alice.rememberPeer(changed))
        XCTAssertEqual(alice.allPeers.first(where:{$0.id==b.id})?.key,b.key)
        for _ in 0..<12 {await alice.syncAccountHistory()}
        let second=Chat();second.state=State();second.state.server=alice.state.server;second.state.automaticEndpoint=false;second.state.relayAccessKey="upgrade-test"
        let logged=await second.authenticate(username:names[0],password:"correct-password-123",signup:false);XCTAssertTrue(logged,second.error)
        for _ in 0..<12 {await second.syncAccountHistory()}
        XCTAssertEqual(second.allPeers.count,2)
        second.selectPeer(b.id);XCTAssertTrue(second.activeMessages.contains {$0.text=="Alice → Bob"},"Active: "+second.activeMessages.map {$0.text+":"+($0.chatID ?? "nil")}.joined(separator:"|")+"; all: "+second.state.messages.map {$0.text+":"+($0.chatID ?? "nil")}.joined(separator:"|"));XCTAssertFalse(second.activeMessages.contains {$0.id==carolMessage.id},"Expected Carol. All: "+second.state.messages.map {$0.text+":"+($0.chatID ?? "nil")}.joined(separator:"|")+"; source: "+alice.state.messages.map {$0.text+":"+($0.chatID ?? "nil")}.joined(separator:"|")+"; source connection: "+alice.connection)
        second.selectPeer(c.id);XCTAssertTrue(second.activeMessages.contains {$0.id==carolMessage.id},"Expected Carol. All: "+second.state.messages.map {$0.text+":"+($0.chatID ?? "nil")}.joined(separator:"|")+"; source: "+alice.state.messages.map {$0.text+":"+($0.chatID ?? "nil")}.joined(separator:"|")+"; source connection: "+alice.connection)
        XCTAssertEqual(second.state.account?.id,a.id)
    }
    func testSingleChatMigrationNeverMovesMessagesToNewContact() throws {
        let chat=Chat(preview:true)
        let first=Invite(id:String(repeating:"a",count:32),key:Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,name:"First")
        let second=Invite(id:String(repeating:"b",count:32),key:Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,name:"Second")
        chat.state=State();chat.state.peer=first;chat.state.messages=[Message(text:"Original history")]
        chat.migrateChats();try chat.rememberPeer(second);chat.selectPeer(second.id)
        XCTAssertTrue(chat.activeMessages.isEmpty)
        chat.selectPeer(first.id);XCTAssertEqual(chat.activeMessages.first?.text,"Original history")
    }
    func testFirstMessageCreatesVerifiedIncomingConversation() async throws {
        let sender=Chat(),receiver=Chat(),original=Chat().state
        defer {sender.state=original;sender.persist();UserDefaults.standard.set(false,forKey:"authLocked")}
        var names=[String]()
        for chat in [sender,receiver] {
            chat.state=State();chat.state.server="http://127.0.0.1:18788";chat.state.automaticEndpoint=false;chat.state.relayAccessKey="upgrade-test"
            let name="direct_"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(16);names.append(name)
            let created=await chat.authenticate(username:name,password:"correct-password-123",signup:true);XCTAssertTrue(created,chat.error)
        }
        sender.addPeer(receiver.invitation)
        XCTAssertTrue(receiver.allPeers.isEmpty)
        let sent=await sender.send(text:"First contact without adding back");XCTAssertTrue(sent)
        await sender.flushOutbox();await receiver.poll()
        XCTAssertEqual(receiver.allPeers.count,1)
        XCTAssertTrue(receiver.activeMessages.contains {$0.text=="First contact without adding back"})
        XCTAssertEqual(receiver.state.peer?.id,sender.state.account?.id)
        XCTAssertEqual(receiver.fingerprint,sender.fingerprint)
    }
    func testLegacyProfileNameFallsBackToLogin() {
        XCTAssertEqual(Profile(name:"Я").displayed(fallback:"@alice").name,"@alice")
        XCTAssertEqual(Profile(name:"  ").displayed(fallback:"@alice").name,"@alice")
        XCTAssertEqual(Profile(name:"Алиса").displayed(fallback:"@alice").name,"Алиса")
    }
    func testPasswordVaultRejectsWrongPasswordAndTampering() throws {
        let plain=try JSONEncoder().encode(IdentityVault(identity:Data(repeating:7,count:32),name:"Test"))
        let sealed=try PasswordVault.seal(plain,password:"correct-password-123")
        XCTAssertEqual(try PasswordVault.open(sealed,password:"correct-password-123"),plain)
        XCTAssertThrowsError(try PasswordVault.open(sealed,password:"incorrect-password-123"))
        var bytes=try XCTUnwrap(Data(base64Encoded:sealed))
        bytes[bytes.count-1] ^= 1
        XCTAssertThrowsError(try PasswordVault.open(bytes.base64EncodedString(),password:"correct-password-123"))
        let old=try JSONDecoder().decode(State.self,from:JSONEncoder().encode(State()))
        XCTAssertNil(old.username)
    }
    func testReplyAndFavoriteThroughLocalRelay() async throws {
        let sender=Chat(), receiver=Chat(),original=Chat().state
        defer {sender.state=original;sender.persist()}
        for chat in [sender,receiver] {
            chat.state=State()
            chat.state.server="http://127.0.0.1:18788"
            chat.state.automaticEndpoint=false
            chat.state.relayAccessKey="upgrade-test"
            await chat.register()
            XCTAssertTrue(chat.error.isEmpty,chat.error)
        }
        let a=try JSONDecoder().decode(Invite.self,from:XCTUnwrap(Data(base64Encoded:sender.invitation)))
        let b=try JSONDecoder().decode(Invite.self,from:XCTUnwrap(Data(base64Encoded:receiver.invitation)))
        sender.state.peer=b
        receiver.state.peer=a
        // Avoid automatic profile publication during this focused protocol check.
        receiver.state.lastProfileHash=nil
        let first=await sender.send(text:"Original")
        XCTAssertTrue(first)
        await sender.flushOutbox()
        let originalID=try XCTUnwrap(sender.state.messages.first?.id)
        let second=await sender.send(text:"Reply",replyTo:originalID)
        XCTAssertTrue(second)
        await sender.flushOutbox()
        await receiver.poll()
        XCTAssertEqual(receiver.state.messages.first(where:{$0.text=="Reply"})?.replyTo,originalID)
        receiver.toggleStar(originalID)
        XCTAssertTrue(Chat().state.starred?.contains(originalID) == true)
        let edit=await sender.send(text:"Edited",kind:"edit",target:originalID)
        XCTAssertTrue(edit)
        await sender.flushOutbox()
        await receiver.poll()
        XCTAssertEqual(receiver.state.messages.first(where:{$0.id==originalID})?.text,"Edited")
        let deletion=await sender.send(kind:"delete",target:originalID)
        XCTAssertTrue(deletion)
        await sender.flushOutbox()
        await receiver.poll()
        XCTAssertEqual(receiver.state.messages.first(where:{$0.id==originalID})?.visible,false)
    }
}
