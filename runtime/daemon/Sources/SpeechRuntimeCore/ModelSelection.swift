import Foundation

/// Preference changes never alter an existing session's resolved model ID.
/// The caller finishes loading the requested model before committing a choice.
actor ModelSelection {
    private(set) var model: String?
    private let configURL: URL?

    init(model: String?, configURL: URL?) {
        self.model = model
        self.configURL = configURL
    }

    func resolve(_ requested: String) throws -> String {
        guard requested == "runtime-default" else { return requested }
        guard let model else { throw RuntimeError.message("no default ASR model is selected") }
        return model
    }

    func select(_ model: String) throws {
        if let configURL {
            let data = try Data(contentsOf: configURL)
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = object["models"] as? [String: Any], models[model] != nil else {
                throw RuntimeError.message("selected model is absent from the saved config; restart the runtime")
            }
            object["defaultModel"] = model
            let updated = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try updated.write(to: configURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        }
        self.model = model
    }
}
