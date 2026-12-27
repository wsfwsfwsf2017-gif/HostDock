import Citadel
import Foundation
import NIOCore
import NIOEmbedded
import Security
import Testing
@testable import HostDockCore
@testable import NIOSSH

@Test func sshExtensionsIgnoreOpaqueValuesAndRejectAmbiguousLists() throws {
    var packet = ByteBuffer()
    packet.writeInteger(UInt8(7))
    packet.writeInteger(UInt32(2))
    packet.writeSSHString("unknown@example.org".utf8)
    packet.writeSSHString([UInt8(255), 0, 1])
    packet.writeSSHString("server-sig-algs".utf8)
    packet.writeSSHString("ssh-ed25519,rsa-sha2-256".utf8)
    var duplicate = packet
    duplicate.setInteger(UInt32(3), at: 1)
    duplicate.writeSSHString("server-sig-algs".utf8)
    duplicate.writeSSHString("ssh-rsa".utf8)
    let message = try packet.readSSHMessage()
    #expect(message == .extensionInfo(serverSignatureAlgorithms: ["ssh-ed25519", "rsa-sha2-256"]))
    #expect(packet.readableBytes == 0)
    #expect(throws: SSHMessage.ParsingError.self) { try duplicate.readSSHMessage() }
}

@Test func rsaUserAuthenticationSignsTheActualRequestWithTheNegotiatedAlgorithm() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostdock-sign-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("identity")
    let generator = Process()
    generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    generator.arguments = ["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", path.path]
    try generator.run()
    generator.waitUntilExit()
    try #require(generator.terminationStatus == 0)
    let pub = try String(contentsOf: path.appendingPathExtension("pub"), encoding: .utf8)
    let originalBlob = try #require(Data(base64Encoded: String(pub.split(separator: " ")[1])))
    // Independently verify the signed bytes against the public key exported by ssh-keygen.
    let exporter = Process()
    exporter.executableURL = generator.executableURL
    exporter.arguments = ["-e", "-m", "PEM", "-f", path.path + ".pub"]
    let pipe = Pipe()
    exporter.standardOutput = pipe
    try exporter.run()
    let exported = pipe.fileHandleForReading.readDataToEndOfFile()
    exporter.waitUntilExit()
    try #require(exporter.terminationStatus == 0)
    let body = String(decoding: exported, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
    let der = try #require(Data(base64Encoded: body))
    let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
    let verifier = try #require(SecKeyCreateWithData(der as CFData, attributes, nil))
    let sessionID = ByteBuffer(string: "test-session")
    func login(_ algorithms: [Substring]?, beforeServiceRequest: Bool = false) throws -> SSHMessage.UserAuthRequestMessage {
        let method = try SSHAuthentication.rsaKey(path: path.path, passphrase: nil).method(username: "fixture")
        let config = SSHClientConfiguration(userAuthDelegate: method, serverAuthDelegate: SSHHostKeyValidator.trustedKeys([]))
        let loop = EmbeddedEventLoop()
        var state = UserAuthenticationStateMachine(role: .client(config), loop: loop, sessionID: sessionID)
        if beforeServiceRequest, let algorithms { try state.receiveExtensionInfo(algorithms) }
        let service = try #require(state.beginAuthentication())
        state.sendServiceRequest(service)
        if !beforeServiceRequest, let algorithms { try state.receiveExtensionInfo(algorithms) }
        let next = try state.receiveServiceAccept(.init(service: service.service))
        loop.run()
        let signed = try next?.wait()
        let request = try #require(signed)
        state.sendUserAuthRequest(request)
        // An authentication rejection must not cause a second, weaker signature.
        let retry = try state.receiveUserAuthFailure(.init(authentications: ["publickey"], partialSuccess: false))
        loop.run()
        #expect(throws: SSHClientError.self) { try retry?.wait() }
        return request
    }
    let cases: [([Substring]?, String, SecKeyAlgorithm)] = [
        (["ssh-rsa", "rsa-sha2-256", "rsa-sha2-512"], "rsa-sha2-512", .rsaSignatureMessagePKCS1v15SHA512),
        (["ssh-rsa", "rsa-sha2-256"], "rsa-sha2-256", .rsaSignatureMessagePKCS1v15SHA256),
        (["ssh-rsa"], "ssh-rsa", .rsaSignatureMessagePKCS1v15SHA1),
        (nil, "ssh-rsa", .rsaSignatureMessagePKCS1v15SHA1),
        (["rsa-sha2-512"], "rsa-sha2-512", .rsaSignatureMessagePKCS1v15SHA512)
    ]
    for (server, name, algorithm) in cases {
        let request = try login(server, beforeServiceRequest: name == "rsa-sha2-256")
        var packet = ByteBuffer()
        packet.writeSSHMessage(.userAuthRequest(request))
        var signed = ByteBuffer()
        signed.writeSSHString(sessionID.readableBytesView)
        let bytes = packet.readableBytesView
        #expect(packet.readInteger(as: UInt8.self) == 50)
        for field in ["fixture", "ssh-connection", "publickey"] {
            #expect(packet.readSSHStringAsString() == field)
        }
        #expect(packet.readSSHBoolean() == true)
        #expect(packet.readSSHStringAsString() == name)
        let publicKeyBytes = packet.readSSHString()
        let blob = try #require(publicKeyBytes)
        #expect(Data(blob.readableBytesView) == originalBlob)
        signed.writeBytes(bytes.prefix(packet.readerIndex))
        let envelopeBytes = packet.readSSHString()
        var envelope = try #require(envelopeBytes)
        #expect(envelope.readSSHStringAsString() == name)
        let signatureBytes = envelope.readSSHString()
        let signature = try #require(signatureBytes)
        #expect(envelope.readableBytes == 0 && packet.readableBytes == 0)
        #expect(SecKeyVerifySignature(verifier, algorithm, Data(signed.readableBytesView) as CFData,
                                      Data(signature.readableBytesView) as CFData, nil))
    }
    for server: [Substring] in [[], ["ssh-ed25519", "rsa-sha2-512-cert-v01@openssh.com"]] {
        #expect(throws: SSHClientError.self) { try login(server) }
    }
}
