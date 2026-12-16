import Foundation

/// Distinguishes "safe to auto-remove" junk from "regenerable but costly" items.
///
/// Living inside `~/Library/Caches` does not by itself make something disposable.
/// Several tools store *installed payloads* (browser binaries, test runners, ML
/// models, toolchains) there, and Xcode keeps slow-to-rebuild device symbols.
/// These are still safe to delete — nothing irreplaceable is lost — but they
/// should be **opt-in** rather than auto-cleaned, because re-acquiring them costs
/// time and bandwidth. `RiskAssessor` turns the note into a `costlyToRegenerate`
/// caution warning.
public enum CautionRules {

    private static let binaries = "Re-downloads binaries on next use"
    private static let tools = "Re-downloads tools and environments on next use"
    private static let models = "Re-downloads ML models on next use"
    private static let mediaAnalysis = "macOS re-analyses your photos and videos (slow)"
    private static let browserProfile = "Holds a browser profile — its sign-ins and cookies would be lost"

    /// Cache directory names that actually hold installed payloads, with the note.
    private static let installedPayloadCaches: [String: String] = [
        "ms-playwright": binaries,          // Playwright browser binaries
        "ms-playwright-go": binaries, "ms-playwright-java": binaries,
        "ms-playwright-python": binaries, "ms-playwright-dotnet": binaries,
        "Cypress": binaries,                // Cypress test-runner binary
        "puppeteer": binaries,              // Puppeteer-managed Chromium
        "electron": binaries, "electron-builder": binaries,   // downloaded Electron runtimes
        "deno": binaries,                   // Deno dependency cache / compiled binaries
        "selenium": binaries,               // Selenium Manager browser drivers
        "ms-playwright-mcp": browserProfile, // Playwright MCP's persistent Chrome profile
        "pypoetry": tools,                  // Poetry virtualenvs and artifacts
        "pre-commit": tools,                // pre-commit hook environments
        "bazel": tools, "Bazel": tools,     // Bazel output base / repository cache
        "JetBrains": tools,                 // IDE indexes and downloaded JDKs
        "huggingface": models,              // Hugging Face hub models
        "torch": models,                    // PyTorch hub checkpoints
        "whisper": models,                  // Whisper speech models
        "com.apple.mediaanalysisd": mediaAnalysis,
        "com.apple.photoanalysisd": mediaAnalysis,
    ]

    /// A caution note if this item is regenerable-but-costly (and should be
    /// offered as opt-in), or nil if it is ordinary disposable junk.
    public static func note(forItemAt url: URL, categoryID: String) -> String? {
        if let note = installedPayloadCaches[url.lastPathComponent] {
            return note
        }
        if categoryID == DeveloperModule.deviceSupport.id {
            return "Xcode re-extracts symbols on next device connect"
        }
        return nil
    }
}
