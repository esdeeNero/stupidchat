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
