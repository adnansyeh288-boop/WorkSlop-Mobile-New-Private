import SwiftUI
import UniformTypeIdentifiers

/// A Files picker for one file, in import mode
/// (`UIDocumentPickerViewController(forOpeningContentTypes:)`),
/// mirroring `DocumentExportPicker`.
///
/// This is the Restore All Data picker: zip only, one file. The
/// picked URL is security-scoped — the caller starts accessing it
/// when the picker answers and stops when the run ends (see
/// `ApplyView`), so the engine can read the zip for the whole
/// restore without copying tens of gigabytes first. The user must
/// keep WorkSlop in the foreground for the run.
struct DocumentImportPicker: UIViewControllerRepresentable {
    /// Called with the picked file URL.
    var onImported: (URL) -> Void
    /// Called when the user dismisses the picker without picking.
    var onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onImported: onImported, onCancelled: onCancelled)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.zip])
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onImported: (URL) -> Void
        let onCancelled: () -> Void

        init(onImported: @escaping (URL) -> Void, onCancelled: @escaping (URL) -> Void) {
            self.onImported = onImported
            self.onCancelled = onCancelled
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let picked = urls.first {
                onImported(picked)
            } else {
                onCancelled()
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancelled()
        }
    }
}
