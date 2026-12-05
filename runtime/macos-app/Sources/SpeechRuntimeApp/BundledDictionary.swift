#if os(macOS)
import Foundation
import SpeechTextTools

/// Ships the maintainer IT-term dictionary inside the app bundle for new installs.
enum BundledDictionary {
    static func resourceURL() -> URL? {
        if let url = AppResources.bundle()?.url(forResource: "BundledDictionary", withExtension: "json") {
            return url
        }
        return Bundle.module.url(forResource: "BundledDictionary", withExtension: "json")
    }

    static func installDefaultIfNeeded(store: DictionaryStore = DictionaryStore()) async {
        guard let url = resourceURL(),
              let data = try? Data(contentsOf: url),
              let document = try? JSONDecoder().decode(DictionaryDocument.self, from: data) else { return }
        guard (try? document.validate()) != nil else { return }
        _ = try? await store.installIfMissing(document)
    }
}
#endif