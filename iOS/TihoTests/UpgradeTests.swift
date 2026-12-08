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
