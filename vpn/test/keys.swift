// Throwaway keys and files for the loopback test, written into the folder given.
import CryptoKit
import Foundation
let dir = CommandLine.arguments[1]
let client = Curve25519.KeyAgreement.PrivateKey(), server = Curve25519.KeyAgreement.PrivateKey()
func b64(_ d: Data) -> String { d.base64EncodedString() }
let conf = """
[Interface]
PrivateKey = \(b64(client.rawRepresentation))
Address = 10.9.0.2/32
[Peer]
PublicKey = \(b64(server.publicKey.rawRepresentation))
Endpoint = 127.0.0.1:51999
AllowedIPs = 10.9.0.0/24
PersistentKeepalive = 21

"""
try! conf.write(toFile: dir + "/client.conf", atomically: true, encoding: .utf8)
try! "\(b64(server.rawRepresentation)) \(b64(client.publicKey.rawRepresentation))\n".write(toFile: dir + "/server.keys", atomically: true, encoding: .utf8)
