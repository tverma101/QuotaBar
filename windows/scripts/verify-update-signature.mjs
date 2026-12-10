import { createHash, createPublicKey, verify } from "node:crypto"
import { readFileSync } from "node:fs"
import { basename } from "node:path"
import { pathToFileURL } from "node:url"

function decodeBase64(encoded) {
  const decoded = Buffer.from(encoded, "base64")
  if (decoded.toString("base64") !== encoded) throw new Error("Invalid Minisign Base64")
  return decoded
}

function minisignLines(encoded, count) {
  // Tauri base64 wraps the standard Minisign public key and signature files.
  const text = decodeBase64(encoded.trim()).toString("utf8")
  const lines = text.trimEnd().split(/\r?\n/)
  if (lines.length !== count || !lines[0].startsWith("untrusted comment: ")) {
    throw new Error("Invalid Minisign envelope")
  }
  return lines
}

export function verifyUpdateSignature(installer, signature, publicKey, installerName) {
  const [, encodedKey] = minisignLines(publicKey, 2)
  const [, encodedSignature, trusted, encodedCommentSignature] = minisignLines(signature, 4)
  const key = decodeBase64(encodedKey)
  const signed = decodeBase64(encodedSignature)
  const commentSignature = decodeBase64(encodedCommentSignature)
  const trustedPrefix = "trusted comment: "
  if (key.length !== 42 || key.subarray(0, 2).toString() !== "Ed"
    || signed.length !== 74 || signed.subarray(0, 2).toString() !== "ED"
    || !signed.subarray(2, 10).equals(key.subarray(2, 10))
    || !trusted.startsWith(trustedPrefix) || commentSignature.length !== 64) {
    throw new Error("Installer signature does not match the updater key or format")
  }

  // Ed25519 SubjectPublicKeyInfo prefix followed by the raw public key.
  const ed25519 = createPublicKey({
    key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), key.subarray(10)]),
    format: "der",
    type: "spki",
  })
  const digest = createHash("blake2b512").update(installer).digest()
  const fileSignature = signed.subarray(10)
  const comment = trusted.slice(trustedPrefix.length)
  const signedComment = Buffer.concat([fileSignature, Buffer.from(comment)])
  if (!verify(null, digest, ed25519, fileSignature) || !verify(null, signedComment, ed25519, commentSignature)) {
    throw new Error("Installer signature did not verify with the embedded updater key")
  }
  if (!comment.split("\t").includes(`file:${installerName}`)) {
    throw new Error("Installer name does not match the signed installer name")
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try {
    const [installer, signature, configPath] = process.argv.slice(2)
    const config = JSON.parse(readFileSync(configPath, "utf8"))
    verifyUpdateSignature(
      readFileSync(installer), readFileSync(signature, "utf8"), config.plugins.updater.pubkey, basename(installer),
    )
    console.log("Installer signature verified against the embedded updater key.")
  } catch (error) {
    console.error(error.message)
    process.exitCode = 1
  }
}
