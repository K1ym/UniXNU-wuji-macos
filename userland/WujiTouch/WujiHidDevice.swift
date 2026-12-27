// SPDX-License-Identifier: BSD-2-Clause-Patent
// The real virtual keyboard. Kept out of the tests, so that they can never type into the host Mac.

import Foundation

enum WujiHidDevice {
    /// Report 1: modifiers, a spare byte, six keys. Report 2: one 16-bit consumer usage. Report 3: FN.
    /// Same collections as Opd2515TouchHid.cpp's kKeyboardDescriptor, without the LED output, with FN.
    private static let descriptor: [UInt8] = [
        0x05, 0x01, 0x09, 0x06, 0xa1, 0x01,             // Generic Desktop / Keyboard, Application
        0x85, OPDTouchBridge.keyboardReportID,
        0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7,             //   modifiers
        0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
        0x95, 0x01, 0x75, 0x08, 0x81, 0x01,             //   spare byte
        0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x26, 0xff, 0x00,
        0x05, 0x07, 0x19, 0x00, 0x2a, 0xff, 0x00, 0x81, 0x00, // six keys
        0x85, OPDTouchBridge.fnReportID,
        0x05, 0xff, 0x09, 0x03,                         //   FN, on Apple's Top Case page
        0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02,
        0x95, 0x07, 0x81, 0x01,                         //   spare bits
        0xc0,
        0x05, 0x0c, 0x09, 0x01, 0xa1, 0x01,             // Consumer / Consumer Control, Application
        0x85, OPDTouchBridge.consumerReportID,
        0x15, 0x00, 0x26, 0xff, 0x03, 0x19, 0x00, 0x2a, 0xff, 0x03,
        0x75, 0x10, 0x95, 0x01, 0x81, 0x00,
        0xc0,
    ]

    /// nil when the kernel refuses (missing entitlement, or a code hash outside the trust bundle).
    static func open() -> OPDTouchBridge.Transport? {
        let properties: [String: Any] = [
            "ReportDescriptor": Data(descriptor),
            "Product": "Wuji Touch Keyboard",
            "VendorID": 0x0627,   // the pair the keyboard type list can name (com.apple.keyboardtype "1-1575-0")
            "ProductID": 0x0001,
            "CountryCode": 0,
            "AppleVendorSupported": true,   // or the system's driver passes over FN
        ]
        guard let device = IOHIDUserDeviceCreateWithOptions(kCFAllocatorDefault, properties as CFDictionary, 0) else { return nil }
        return { report in IOHIDUserDeviceHandleReport(device, report, report.count) }
    }
}
