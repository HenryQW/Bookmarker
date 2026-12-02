// Verify the appcast against the archive and the public key embedded in the signed app.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("verify-update: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 6 else { fail("usage: verify-update.swift <app> <archive> <appcast> <expected public key> <expected URL>") }
let infoURL = URL(fileURLWithPath: args[1]).appendingPathComponent("Contents/Info.plist")
guard let data = try? Data(contentsOf: infoURL),
      let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
      let encodedKey = info["SUPublicEDKey"] as? String, encodedKey == args[4],
      let key = Data(base64Encoded: encodedKey),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { fail("invalid or unexpected SUPublicEDKey in app") }
guard let archive = FileManager.default.contents(atPath: args[2]) else { fail("cannot read archive") }
guard let appcast = try? XMLDocument(contentsOf: URL(fileURLWithPath: args[3])),
      let items = try? appcast.nodes(forXPath: "/rss/channel/item"), items.count == 1,
      let item = items.first as? XMLElement,
      item.elements(forName: "enclosure").count == 1,
      let enclosure = item.elements(forName: "enclosure").first else { fail("expected one appcast item and enclosure") }
let ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
guard let signature = enclosure.attribute(forLocalName: "edSignature", uri: ns)?.stringValue.flatMap({ Data(base64Encoded: $0) }),
      publicKey.isValidSignature(signature, for: archive) else { fail("archive signature does not match SUPublicEDKey") }
guard enclosure.attribute(forName: "length")?.stringValue == String(archive.count) else { fail("archive length mismatch") }
guard let urlString = enclosure.attribute(forName: "url")?.stringValue, urlString == args[5],
      let url = URL(string: urlString), url.scheme == "https",
      url.lastPathComponent == URL(fileURLWithPath: args[2]).lastPathComponent else { fail("invalid archive URL") }
let version = item.elements(forLocalName: "version", uri: ns).first?.stringValue
guard let appVersion = info["CFBundleVersion"] as? String, version == appVersion else { fail("appcast version does not match CFBundleVersion") }
guard let shortVersion = info["CFBundleShortVersionString"] as? String,
      item.elements(forLocalName: "shortVersionString", uri: ns).first?.stringValue == shortVersion else { fail("appcast short version does not match app") }
print("verify-update: signature, length and versions match")
