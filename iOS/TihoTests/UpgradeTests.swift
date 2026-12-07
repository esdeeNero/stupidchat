import XCTest
import CryptoKit
@testable import StupidChat

@MainActor final class UpgradeTests: XCTestCase {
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
