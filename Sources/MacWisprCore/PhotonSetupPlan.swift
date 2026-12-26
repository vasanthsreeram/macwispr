import Foundation

/// The commands that install Moondream's Photon runtime for Parakeet Redux.
///
/// Preferred path: the `uv` binary bundled in the app creates a venv on a
/// uv-managed CPython and installs pinned packages. This needs no system Python
/// and is roughly 10x faster than `python -m venv` + pip on a cold cache.
/// Fallback (dev builds without a bundled uv): system `python3` + pip.
public struct PhotonSetupPlan: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let label: String
        /// Progress fraction to report when this step starts.
        public let progress: Double
        public let executable: String
        public let arguments: [String]
        public let environment: [String: String]
    }

    public enum Method: String, Equatable, Sendable {
        case uv
        case pip
    }

    /// Bump when the package pins or layout change; forces a clean reinstall.
    public static let runtimeVersion = "photon-runtime-4"
    public static let pythonVersion = "3.12"
    /// Every package, exactly as verified end to end with `moondream/parakeet-redux`.
    /// Loose pins broke new installs twice: torch 2.15 (no kestrel native library)
    /// and tokenizers 1.0 (`Tokenizer.token_to_id` removed, 15 Dec 2026).
    public static let packages = [
        "anyio==4.16.0",
        "certifi==2026.11.20",
        "click==8.5.1",
        "filelock==4.7.0",
        "fsspec==2026.9.0",
        "h11==0.16.0",
        "hf-xet==1.8.2",
        "httpcore==1.0.9",
        "httpcore2==2.18.2",
        "httpx==0.29.0",
        "httpx2==2.18.2",
        "huggingface-hub==2.8.0",
        "idna==3.22",
        "jinja2==3.1.6",
        "kestrel==0.9.1",
        "kestrel-kernels==0.7.4",
        "kestrel-mps-torch-ext==0.1.2",
        "kestrel-native==0.1.8",
        "markupsafe==3.0.4",
        "moondream==2.6.1",
        "mpmath==1.3.0",
        "networkx==3.7",
        "numpy==2.5.5",
        "packaging==26.4",
        "pillow==13.0.0",
        "pyyaml==6.0.5",
        "safetensors==0.8.0",
        "setuptools==84.2.1",
        "sympy==1.14.0",
        "tokenizers==0.23.3",
        "torch==2.14.1",
        "torch-c-dlpack-ext==0.1.5",
        "tqdm==4.70.2",
        "truststore==0.10.5",
        "typing-extensions==4.16.0",
    ]

    /// Whether a runtime installed by an older MacWispr still works, judged by its
    /// `site-packages` entries. Saves those users a 700 MB reinstall.
    public static func isCompatible(sitePackages entries: [String]) -> Bool {
        func version(_ package: String) -> [Int]? {
            let prefix = package + "-", suffix = ".dist-info"
            guard let e = entries.first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }) else { return nil }
            return e.dropFirst(prefix.count).dropLast(suffix.count).split(separator: ".").prefix(2).compactMap { Int($0) }
        }
        guard entries.contains("moondream-2.6.1.dist-info"), entries.contains("kestrel-0.9.1.dist-info"),
              let torch = version("torch"), torch.count == 2, torch[0] == 2, (9...14).contains(torch[1]),
              let tokenizers = version("tokenizers"), tokenizers.first == 0 else { return false }
        return true
    }

    public let method: Method
    public let root: URL
    public let steps: [Step]

    public var venvDirectory: URL { Self.venvDirectory(root: root) }
    public var venvPython: URL { venvDirectory.appendingPathComponent("bin/python") }

    public static func venvDirectory(root: URL) -> URL {
        root.appendingPathComponent("venv", isDirectory: true)
    }

    /// Build the plan, or nil when neither uv nor Python 3 is available.
    public static func make(root: URL, uvPath: String?, pythonPath: String?) -> PhotonSetupPlan? {
        let venv = venvDirectory(root: root).path
        let venvPython = venvDirectory(root: root).appendingPathComponent("bin/python").path

        if let uv = uvPath {
            let env = uvEnvironment(root: root)
            return PhotonSetupPlan(method: .uv, root: root, steps: [
                Step(
                    label: "Preparing speech runtime…",
                    progress: 0.05,
                    executable: uv,
                    arguments: [
                        "venv", "--quiet",
                        "--python", pythonVersion,
                        "--managed-python",
                        venv,
                    ],
                    environment: env
                ),
                Step(
                    label: "Installing speech runtime…",
                    progress: 0.2,
                    executable: uv,
                    arguments: ["pip", "install", "--quiet", "--python", venvPython] + packages,
                    environment: env
                ),
            ])
        }

        if let python = pythonPath {
            return PhotonSetupPlan(method: .pip, root: root, steps: [
                Step(
                    label: "Preparing speech runtime…",
                    progress: 0.05,
                    executable: python,
                    arguments: ["-m", "venv", venv],
                    environment: [:]
                ),
                Step(
                    label: "Installing speech runtime…",
                    progress: 0.2,
                    executable: venvPython,
                    arguments: ["-m", "pip", "install", "--quiet", "--disable-pip-version-check"] + packages,
                    environment: [:]
                ),
            ])
        }
        return nil
    }

    /// uv state lives under `root`, so deleting the model removes everything.
    public static func uvEnvironment(root: URL) -> [String: String] {
        [
            "UV_PYTHON_INSTALL_DIR": root.appendingPathComponent("python", isDirectory: true).path,
            "UV_CACHE_DIR": root.appendingPathComponent("uv-cache", isDirectory: true).path,
            "UV_NO_CONFIG": "1",
            "UV_PYTHON_DOWNLOADS": "automatic",
        ]
    }

    /// Environment for the sidecar server process.
    /// Once the weights are on disk the Hub stays offline so loads never wait on
    /// the network.
    public static func serverEnvironment(weightsReady: Bool) -> [String: String] {
        var env = [
            "TOKENIZERS_PARALLELISM": "false",
            "HF_HUB_DISABLE_TELEMETRY": "1",
            "HF_HUB_DISABLE_PROGRESS_BARS": "1",
            "PYTHONUNBUFFERED": "1",
        ]
        if weightsReady {
            env["HF_HUB_OFFLINE"] = "1"
        }
        return env
    }

    /// Vendor variables that could point Photon at moondream services.
    public static let strippedEnvironmentKeys = ["MOONDREAM_API_KEY", "MOONDREAM_API_BASE_URL"]

    /// Child-process environment: `base` minus vendor keys, plus `serverEnvironment`.
    public static func sidecarEnvironment(base: [String: String], weightsReady: Bool) -> [String: String] {
        var env = base
        for k in strippedEnvironmentKeys { env.removeValue(forKey: k) }
        for (k, v) in serverEnvironment(weightsReady: weightsReady) { env[k] = v }
        return env
    }
}
