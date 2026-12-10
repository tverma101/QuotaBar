import { createHash, generateKeyPairSync, sign } from "node:crypto"
import { describe, expect, it } from "vitest"
import { verifyUpdateSignature } from "./verify-update-signature.mjs"

const installer = Buffer.from("Windows installer fixture")
const keyID = Buffer.alloc(8, 1)
const installerName = "QuotaBar_0.7.10-beta.7_x64-setup.exe"
const comment = `timestamp:1796935451\tfile:${installerName}`

function envelope(...lines) {
  return Buffer.from(["untrusted comment: fixture", ...lines, ""].join("\n")).toString("base64")
}

function signedInstaller() {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519")
  const rawKey = publicKey.export({ format: "der", type: "spki" }).subarray(-32)
  const key = envelope(Buffer.concat([Buffer.from("Ed"), keyID, rawKey]).toString("base64"))
  const digest = createHash("blake2b512").update(installer).digest()
  const fileSignature = sign(null, digest, privateKey)
  const signed = Buffer.concat([Buffer.from("ED"), keyID, fileSignature]).toString("base64")
  const commentSignature = sign(null, Buffer.concat([fileSignature, Buffer.from(comment)]), privateKey).toString("base64")
  return { key, signed, commentSignature }
}

describe("Tauri installer signature", () => {
  it("verifies the installer and authenticated comment against the updater key", () => {
    const { key, signed, commentSignature } = signedInstaller()
    const signature = envelope(signed, `trusted comment: ${comment}`, commentSignature)
    expect(() => verifyUpdateSignature(installer, signature, key, installerName)).not.toThrow()
    expect(() => verifyUpdateSignature(Buffer.from("tampered"), signature, key, installerName)).toThrow(/did not verify/)
    expect(() => verifyUpdateSignature(installer, signature, signedInstaller().key, installerName)).toThrow(/did not verify/)
    expect(() => verifyUpdateSignature(installer, signature, key, "replaced-setup.exe")).toThrow(/signed installer name/)
    const modifiedComment = envelope(signed, "trusted comment: replaced", commentSignature)
    expect(() => verifyUpdateSignature(installer, modifiedComment, key, installerName)).toThrow(/did not verify/)
  })
})
