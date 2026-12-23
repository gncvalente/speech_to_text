import Foundation

public struct PromptRule: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var activationDescription: String
    public var prompt: String

    public init(id: UUID = UUID(), activationDescription: String, prompt: String) {
        self.id = id
        self.activationDescription = activationDescription
        self.prompt = prompt
    }

    public static let defaults: [PromptRule] = [
        PromptRule(
            activationDescription: "Email — usa questa azione quando chiedo di comporre, rispondere o migliorare una email.",
            prompt: "Scrivi una email chiara e concisa usando il contenuto dettato. Conserva fatti, intenzione, destinatario e tono richiesto. Se oggetto, saluto o firma non sono specificati, non inventare dati personali. Restituisci soltanto la email pronta da inviare."
        ),
        PromptRule(
            activationDescription: "Prompt — usa questa azione quando chiedo di creare, dettagliare o migliorare un prompt.",
            prompt: "Trasforma il contenuto dettato in un prompt preciso e operativo. Esplicita obiettivo, contesto, vincoli, formato dell'output e criteri di qualità quando sono deducibili. Non aggiungere requisiti non richiesti. Restituisci soltanto il prompt finale."
        ),
        PromptRule(
            activationDescription: "Codice — usa questa azione quando chiedo di scrivere, correggere o spiegare codice.",
            prompt: "Produci il codice richiesto dal contenuto dettato. Rispetta linguaggio, comportamento e vincoli nominati. Preferisci la soluzione più semplice corretta. Se la richiesta chiede codice da inserire direttamente, restituisci soltanto il codice senza introduzioni né recinzioni Markdown."
        )
    ]
}

public enum TextGenerationFailure: Error, Hashable, Sendable, CustomStringConvertible {
    case network
    case timeout
    case rateLimited
    case provider
    case account(reason: String)
    case malformedResponse
    case invalidRequest(reason: String)

    public var isRetryable: Bool {
        if case .invalidRequest = self { return false }
        return true
    }

    public var description: String {
        switch self {
        case .network: return "Network connection error"
        case .timeout: return "AI processing request timed out"
        case .rateLimited: return "Rate limit exceeded"
        case .provider: return "AI provider error"
        case .account(let reason): return "Account error: \(reason)"
        case .malformedResponse: return "Invalid response from AI provider"
        case .invalidRequest(let reason): return "Invalid AI request: \(reason)"
        }
    }
}

public protocol TextGenerationPort: Sendable {
    func generate(transcript: String, rules: [PromptRule], apiKey: String) async throws -> String
}
