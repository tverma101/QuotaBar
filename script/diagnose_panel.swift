#!/usr/bin/env swift
import AppKit
import Foundation

let help = """
Usage: swift script/diagnose_panel.swift [--peek quota|tps] [--bundle-id ID]

Capture the running QuotaBar panel without changing focus. With --peek, open the
selected mode before capturing it. The app must be launched with
QUOTABAR_PANEL_DIAGNOSTICS=1. The default target is the development app.
"""

func fail(_ message: String, status: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var bundleID = "com.tverma101.quotabar.dev"
var mode: String?
while !arguments.isEmpty {
    switch arguments.removeFirst() {
    case "--help", "-h":
        print(help)
        exit(0)
    case "--peek":
        guard let value = arguments.first, ["quota", "tps"].contains(value) else { fail(help) }
        mode = arguments.removeFirst()
    case "--bundle-id":
        guard let id = arguments.first, !id.isEmpty, !id.hasPrefix("-") else { fail(help) }
        bundleID = arguments.removeFirst()
    default:
        fail(help)
    }
}

guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count == 1 else {
    fail("Expected one running QuotaBar instance with bundle ID \(bundleID).", status: 1)
}
let initialFocus = NSWorkspace.shared.frontmostApplication?.processIdentifier
let id = UUID().uuidString
let center = DistributedNotificationCenter.default()
let observer = center.addObserver(
    forName: Notification.Name("com.quotabar.diagnostics.panelSnapshot"),
    object: id,
    queue: .main
) { notification in
    if let error = notification.userInfo?["error"] as? String {
        fail(error, status: 1)
    }
    guard let fields = notification.userInfo as? [String: Any],
          let png = fields["png"] as? String, FileManager.default.isReadableFile(atPath: png)
    else { fail("The app did not return a readable panel image.", status: 1) }
    let finalFocus = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var output = fields
    if let initialFocus, let finalFocus {
        output["frontmostAppChanged"] = initialFocus != finalFocus
    }
    do {
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        FileHandle.standardOutput.write(data + Data([10]))
        exit(0)
    } catch {
        fail("Could not encode the panel result.", status: 1)
    }
}
var parameters = ["bundleID": bundleID, "requestID": id]
parameters["mode"] = mode
center.postNotificationName(
    Notification.Name("com.quotabar.diagnostics"), object: "panelSnapshot",
    userInfo: parameters, deliverImmediately: true
)
RunLoop.main.run(until: Date().addingTimeInterval(6))
center.removeObserver(observer)
fail("No response from the QuotaBar diagnostic bridge.", status: 1)
