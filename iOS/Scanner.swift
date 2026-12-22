import AVFoundation
import SwiftUI
import VisionKit

/// Whether this device can scan a pairing code, and if not, why.
enum PairingCamera {
    case ready, notAsked, off, restricted, unsupported

    @MainActor static var current: PairingCamera {
        guard DataScannerViewController.isSupported else { return .unsupported }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return DataScannerViewController.isAvailable ? .ready : .restricted
        case .notDetermined: return .notAsked
        case .denied: return .off
        default: return .restricted
        }
    }
}

/// Scans the pairing QR code that iMCP shows on the Mac.
struct PairingScanner: UIViewControllerRepresentable {
    var active: Bool = true
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        if active, !scanner.isScanning {
            try? scanner.startScanning()
        } else if !active, scanner.isScanning {
            scanner.stopScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            for item in addedItems {
                if case .barcode(let barcode) = item, let text = barcode.payloadStringValue,
                    let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                    MobilePairingCode(url: url) != nil
                {
                    dataScanner.stopScanning()
                    found(text)
                    return
                }
            }
        }
    }
}
