import Foundation
import Network
import Testing
import WebKit
@testable import MyTermRemote

@Test func aHostIsTheServersWhenThisDeviceCannotUseItsAddress() async {
    for host in ["localhost", "10.0.0.1", "nas", "printer.local", "intranet.corp.example", "split.corp.example",
                 "overlay.corp.example", "only-the-server-knows.corp.example"] {
        #expect(await RemoteLoopback.placement(of: host, resolve: tabNetwork) == .server, "\(host)")
    }
    #expect(await RemoteLoopback.placement(of: "public.example", resolve: tabNetwork) == .device)
    #expect(RemoteNames.isPrivate(Data([UInt8](repeating: 0, count: 10) + [0xff, 0xff, 172, 16, 0, 1])))
    #expect(RemoteNames.isPrivate(Data([0xfd] + [UInt8](repeating: 0, count: 15))))
    #expect(!RemoteNames.isPrivate(Data([0x26, 0x06] + [UInt8](repeating: 1, count: 14))))
}

@MainActor @Test func aNamedHostKeepsItsNameAndAnAddressIsRenamed() async {
    let tab = RemoteTabReach(scope: tabScope, resolve: tabNetwork)
    #expect(await tab.open(tabURL("https://public.example/a")) == tabURL("https://public.example/a"))
    #expect(tab.proxiedNames.isEmpty)
    #expect(await tab.open(tabURL("https://Intranet.corp.example/a")) == tabURL("https://Intranet.corp.example/a"))
    #expect(tab.matchDomains.contains("intranet.corp.example"))
    let local = await tab.open(tabURL("http://localhost:3000/b"))
    #expect(local.host()?.hasSuffix(RemoteLoopback.loopbackSuffix) == true && local.port == 3000)
    #expect(!tab.matchDomains.contains(""))
}

@MainActor @Test func aPublicPageCannotGoWhereTheTabWasNeverOpened() async throws {
    let tab = RemoteTabReach(scope: tabScope, resolve: tabNetwork)
    let page = tabURL("https://public.example/")
    let made = tabURL("http://\(RemoteLoopback.virtualHost(for: "localhost", scope: tabScope)):3000/")
    for target in ["http://localhost:3000/", "http://intranet.corp.example/", "http://nas/", made.absoluteString] {
        await #expect(throws: RemoteTabReach.Refusal.publicPage) { try await tab.follow(tabURL(target), from: page) }
        await #expect(throws: RemoteTabReach.Refusal.publicPage) { try await tab.follow(tabURL(target), from: nil) }
    }
    #expect(try await tab.follow(tabURL("https://public.example/next"), from: page) == tabURL("https://public.example/next"))

    // Opened by a person, its own pages go on, and a sign-in elsewhere may send the tab back.
    let opened = await tab.open(tabURL("http://localhost:3000/"))
    let second = try await tab.follow(tabURL("http://intranet.corp.example/api"), from: opened)
    #expect(second == tabURL("http://intranet.corp.example/api") && tab.proxiedNames == ["intranet.corp.example"])
    #expect(try await tab.follow(tabURL("http://localhost:3000/back"), from: page).host() == opened.host())
    await #expect(throws: RemoteTabReach.Refusal.publicPage) { try await tab.follow(tabURL("http://nas/"), from: page) }
}
