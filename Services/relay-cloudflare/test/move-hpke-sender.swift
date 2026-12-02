import CryptoKit
import Foundation

struct Request: Decodable {
    let recipientKey: Data
    let info: Data
    let associatedData: Data
    let plaintext: Data
}

struct Result: Encodable {
    let encapsulation: Data
    let ciphertext: Data
}

let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
let recipient = try P256.KeyAgreement.PublicKey(x963Representation: request.recipientKey)
var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: .P256_SHA256_AES_GCM_256, info: request.info)
let ciphertext = try sender.seal(request.plaintext, authenticating: request.associatedData)
let result = Result(encapsulation: sender.encapsulatedKey, ciphertext: ciphertext)
try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result))
