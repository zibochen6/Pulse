import Foundation

struct CodexReasoningOption: Codable, Equatable, Sendable, Hashable {
  let effort: String
  let description: String
}

struct CodexModelInfo: Codable, Equatable, Sendable, Identifiable {
  let id: String
  let displayName: String
  let description: String
  let isDefault: Bool
  let defaultReasoningEffort: String?
  let supportedReasoningEfforts: [CodexReasoningOption]
}

struct CodexModelCatalog: Equatable, Sendable {
  let binaryPath: String
  let models: [CodexModelInfo]
  let configuredModel: String?
  let configuredEffort: String?
}

enum CodexModelCatalogError: LocalizedError, Equatable {
  case noModels

  var errorDescription: String? {
    switch self {
    case .noModels:
      PulseLocalization.string("Codex did not report any available models.")
    }
  }
}

protocol CodexModelCatalogReading: Sendable {
  func readModelCatalog() async throws -> CodexModelCatalog
}

enum CodexModelCatalogDecoder {
  static func decodeModelListPage(_ response: Data) throws -> (
    models: [CodexModelInfo], nextCursor: String?
  ) {
    guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any]
    else { throw CodexUsageError.invalidResponse }
    if object["error"] != nil { throw CodexUsageError.serverRejected }
    guard let rawResult = object["result"] as? [String: Any],
      let resultData = try? JSONSerialization.data(withJSONObject: rawResult),
      let page = try? JSONDecoder().decode(ModelListResult.self, from: resultData)
    else { throw CodexUsageError.invalidResponse }

    var models: [CodexModelInfo] = []
    var seen = Set<String>()
    for item in page.data {
      guard item.hidden != true else { continue }
      let rawID = (item.model ?? item.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawID.isEmpty, seen.insert(rawID).inserted else { continue }
      let rawName = (item.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let displayName = rawName.isEmpty ? rawID : rawName
      let description = (item.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

      var efforts: [CodexReasoningOption] = []
      var seenEfforts = Set<String>()
      for option in item.supportedReasoningEfforts ?? [] {
        let effort = option.reasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !effort.isEmpty, seenEfforts.insert(effort).inserted else { continue }
        let detail = (option.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        efforts.append(CodexReasoningOption(effort: effort, description: detail))
      }

      let rawDefaultEffort = item.defaultReasoningEffort?.trimmingCharacters(
        in: .whitespacesAndNewlines)
      let defaultEffort =
        rawDefaultEffort.flatMap { $0.isEmpty ? nil : $0 }
        ?? (efforts.contains(where: { $0.effort == "medium" })
          ? "medium" : efforts.first?.effort)

      models.append(
        CodexModelInfo(
          id: rawID,
          displayName: displayName,
          description: description,
          isDefault: item.isDefault ?? false,
          defaultReasoningEffort: defaultEffort,
          supportedReasoningEfforts: efforts
        ))
    }

    let cursor = page.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (models, cursor.flatMap { $0.isEmpty ? nil : $0 })
  }

  static func decodeConfiguredDefaults(_ response: Data) -> (model: String?, effort: String?) {
    guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
      object["error"] == nil,
      let result = object["result"] as? [String: Any],
      let config = result["config"] as? [String: Any]
    else { return (nil, nil) }

    let model = (config["model"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let effort = (config["model_reasoning_effort"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return (
      model.flatMap { $0.isEmpty ? nil : $0 },
      effort.flatMap { $0.isEmpty ? nil : $0 }
    )
  }

  private struct ModelListResult: Decodable {
    let data: [RawModel]
    let nextCursor: String?
  }

  private struct RawModel: Decodable {
    let id: String?
    let model: String?
    let displayName: String?
    let description: String?
    let hidden: Bool?
    let isDefault: Bool?
    let defaultReasoningEffort: String?
    let supportedReasoningEfforts: [RawReasoningOption]?
  }

  private struct RawReasoningOption: Decodable {
    let reasoningEffort: String
    let description: String?
  }
}
