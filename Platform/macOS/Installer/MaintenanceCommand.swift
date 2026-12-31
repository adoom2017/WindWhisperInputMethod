import Foundation

enum MaintenanceCommand {
    static func runIfRequested(arguments: [String]) -> Int32? {
        guard let command = arguments.dropFirst().first else {
            return nil
        }

        guard command.hasPrefix("--") else {
            return nil
        }

        switch command {
        case "--register-input-source":
            return registerInputSource()
        case "--enable-input-source":
            return updateInputSource(action: "enable") { $0.enable() }
        case "--enable-input-method-parent":
            return updateInputSource(
                action: "enable parent",
                manager: InputSourceManager(inputModeIdentifier: InputSourceMetadata.bundleIdentifier)
            ) { $0.enable() }
        case "--disable-input-source":
            return updateInputSource(action: "disable") { $0.disable() }
        case "--disable-input-source-id":
            guard arguments.count == 3 else {
                fputs("windwhisper: --disable-input-source-id requires one identifier\n", stderr)
                return EXIT_FAILURE
            }
            return updateInputSource(
                action: "disable \(arguments[2])",
                manager: InputSourceManager(inputModeIdentifier: arguments[2])
            ) { $0.disable() }
        case "--disable-input-method-parent":
            return updateInputSource(
                action: "disable parent",
                manager: InputSourceManager(inputModeIdentifier: InputSourceMetadata.bundleIdentifier)
            ) { $0.disable() }
        case "--select-input-source":
            return updateInputSource(action: "select") { $0.select() }
        case "--select-input-source-id":
            guard arguments.count == 3 else {
                fputs("windwhisper: --select-input-source-id requires one identifier\n", stderr)
                return EXIT_FAILURE
            }
            return updateInputSource(
                action: "select \(arguments[2])",
                manager: InputSourceManager(inputModeIdentifier: arguments[2])
            ) { $0.select() }
        case "--input-source-status":
            printInputSourceStatus()
            return EXIT_SUCCESS
        case "--input-method-parent-status":
            printInputSourceStatus(
                manager: InputSourceManager(inputModeIdentifier: InputSourceMetadata.bundleIdentifier)
            )
            return EXIT_SUCCESS
        case "--current-input-source":
            print(InputSourceManager.currentInputSourceIdentifier() ?? "<missing>")
            return EXIT_SUCCESS
        case "--diagnose":
            printDiagnostics()
            return EXIT_SUCCESS
        case "--engine-smoke":
            return EngineSmokeTest.run(arguments: arguments)
        case "--context-model-smoke":
            return ContextModelSmokeTest.run(arguments: arguments)
        case "--translation-smoke":
            return TranslationSmokeTest.run(arguments: arguments)
        case "--m3-smoke":
            return M3SmokeTest.run()
        case "--m4-smoke":
            return M4SmokeTest.run()
        case "--m5-smoke":
            return M5SmokeTest.run()
        case "--m6-smoke":
            return EngineSmokeTest.run(arguments: arguments)
        case "--m7-smoke":
            return MainActor.assumeIsolated {
                M7SmokeTest.run(arguments: arguments)
            }
        case "--m8-smoke":
            return MainActor.assumeIsolated {
                M8SmokeTest.run(arguments: arguments)
            }
        case "--m5-preview":
            return MainActor.assumeIsolated {
                M5SmokeTest.preview()
            }
        case "--mode-indicator-preview":
            return MainActor.assumeIsolated {
                M5SmokeTest.previewInputModeIndicator()
            }
        case "--help":
            printHelp()
            return EXIT_SUCCESS
        default:
            fputs("windwhisper: unknown command: \(command)\n", stderr)
            printHelp()
            return EXIT_FAILURE
        }
    }

    private static func registerInputSource() -> Int32 {
        let status = InputSourceManager().registerCurrentBundle()
        guard status == noErr else {
            fputs("windwhisper: TISRegisterInputSource failed (status \(status))\n", stderr)
            return EXIT_FAILURE
        }

        print("Registered input source: \(InputSourceMetadata.inputModeIdentifier)")
        return EXIT_SUCCESS
    }

    private static func updateInputSource(
        action: String,
        manager: InputSourceManager = InputSourceManager(),
        operation: (InputSourceManager) -> OSStatus?
    ) -> Int32 {
        guard let status = operation(manager) else {
            fputs("windwhisper: input source not found\n", stderr)
            return EXIT_FAILURE
        }
        guard status == noErr else {
            fputs("windwhisper: \(action) failed (status \(status))\n", stderr)
            return EXIT_FAILURE
        }
        print("Input source action succeeded: \(action)")
        return EXIT_SUCCESS
    }

    private static func printInputSourceStatus(manager: InputSourceManager = InputSourceManager()) {
        guard let state = manager.state() else {
            print("found=false")
            return
        }
        print("found=true")
        print("identifier=\(state.identifier)")
        print("enabled=\(state.isEnabled)")
        print("selected=\(state.isSelected)")
        print("selectCapable=\(state.isSelectCapable)")
    }

    private static func printDiagnostics() {
        let bundle = Bundle.main
        let bundleIdentifier = bundle.bundleIdentifier ?? "<missing>"
        let connectionName =
            bundle.object(
                forInfoDictionaryKey: InputSourceMetadata.connectionNameKey
            ) as? String ?? "<missing>"

        print("bundleIdentifier=\(bundleIdentifier)")
        print("bundlePath=\(bundle.bundlePath)")
        print("connectionName=\(connectionName)")
        print("inputModeIdentifier=\(InputSourceMetadata.inputModeIdentifier)")
        print("executableArchitecture=\(executableArchitecture)")
    }

    private static var executableArchitecture: String {
        #if arch(arm64)
            "arm64"
        #elseif arch(x86_64)
            "x86_64"
        #else
            "unknown"
        #endif
    }

    private static func printHelp() {
        print(
            """
            Usage: windwhisper [command]

              --register-input-source  Register this installed bundle with macOS
              --enable-input-source    Enable the Simplified Chinese input mode
              --enable-input-method-parent Enable the parent input method
              --disable-input-source   Disable the Simplified Chinese input mode
              --disable-input-source-id Disable an input source by identifier
              --disable-input-method-parent Disable the parent input method
              --select-input-source    Select the Simplified Chinese input mode
              --select-input-source-id Select an enabled input source by identifier
              --input-source-status    Print registration and selection state
              --input-method-parent-status Print parent registration state
              --current-input-source   Print the current keyboard input source ID
              --diagnose               Print non-sensitive bundle diagnostics
              --engine-smoke           Run the isolated input engine integration test
              --m3-smoke               Run the M3 key mapping and composition test
              --m4-smoke               Run the M4 candidate window and interaction test
              --m5-smoke               Run the M5 native material and layout test
              --m5-preview             Show the M5 candidate window visual preview
              --mode-indicator-preview Show the English mode indicator visual preview
              --m6-smoke               Run the M6 schemas, auxiliary code, and upgrade test
              --m7-smoke               Run the M7 settings, synchronization, and diagnostics test
              --m8-smoke               Run the M8 performance and reliability test
              --help                   Show this help
            """
        )
    }
}
