import Foundation
import SwiftUI

/// In-app language selection (job 4, user order 2026-10-27).
///
/// History, stated honestly in code because it changes behaviour:
/// an earlier order (2026-10-13) removed the in-app picker and pinned
/// AppleLanguages to English at launch. The 2026-10-27 order
/// re-introduces a language menu on Home, so the pin is replaced by
/// this store: the user's choice wins, English is the default when
/// nothing was ever chosen. Nothing else about language handling
/// changes: SwiftUI's LocalizedStringKey lookup still reads
/// AppleLanguages, so a new choice only takes effect on the next
/// launch — the picker says so, and never pretends otherwise.
///
/// Supported codes, in the user's ordered list: English (primary,
/// built-in), Indonesian, Vietnamese, Chinese Simplified (zh-Hans),
/// Russian, Japanese. Display names are the languages' own names and
/// are deliberately NOT translated per locale.
enum AppLanguage: String, CaseIterable, Identifiable {
    case en
    case id
    case vi
    case zhHans = "zh-Hans"
    case ru
    case ja

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .en: return "English"
        case .id: return "Indonesia"
        case .vi: return "Tiếng Việt"
        case .zhHans: return "中文（简体）"
        case .ru: return "Русский"
        case .ja: return "日本語"
        }
    }

    /// The stored choice, or English when nothing was chosen.
    static var current: AppLanguage {
        let stored = UserDefaults.standard.string(forKey: "appLanguage") ?? "en"
        return AppLanguage(rawValue: stored) ?? .en
    }

    static func save(_ language: AppLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: "appLanguage")
    }

    /// Apply the stored choice (or the English default) to
    /// AppleLanguages before any view is built. Call once, at launch.
    static func applyAtLaunch() {
        UserDefaults.standard.set([current.rawValue], forKey: "AppleLanguages")
    }
}

/// The Home language picker: a sheet listing the six languages, with
/// a checkmark on the current one. Selecting a language saves it and
/// shows the existing "restart to apply" note; it does NOT attempt
/// to re-localise the running UI in place, because AppleLanguages
/// is read at launch.
struct LanguagePickerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var saved: AppLanguage?

    var body: some View {
        NavigationStack {
            List {
                ForEach(AppLanguage.allCases) { language in
                    Button {
                        AppLanguage.save(language)
                        saved = language
                    } label: {
                        HStack {
                            Text(verbatim: language.displayName)
                            Spacer()
                            if language == (saved ?? AppLanguage.current) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Section {
                    if let saved {
                        Text("Language saved. Restart the app to apply it.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Restart the app to apply the new language.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(LocalizedStringKey("Choose language"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
