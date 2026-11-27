- This is a companion app to "Warplet" (dvcrn/warplet)
- All main logic code is to be written in AppKit, while individual views (leafs) should use SwiftUI
- This project uses the new xcode json format in project.xcproj
- This app is not distributed through the AppStore due to sandboxing requirements, and instead works as a companion app that is distributed through notarization + sparkle

## Happy path

- The user can add any kinds of mcp servers to the app, and we have to start them: `npx -y`, `uvx` `/some/path/to/a/bin --mcp`
- We have to keep those running in the background and stream the logs into the log panel
- We have to be able to start/stop these servers, and show when something failed to start

## Layers

- **Model** (`Models/`): plain `struct`/`enum` domain data (`MCPServerConfig`, `ServerStatus`, `LogEntry`). Value types, `Sendable`, Foundation only. No I/O and no display strings
- **Service** (`Services/`): talks to the OS or the outside world (processes, sockets, HTTP, Keychain, files). Not `@Observable`, holds only resource handles, reports through return values, `async`, or callbacks. Knows nothing about stores or views
- **Store** (`Stores/`): `@Observable @MainActor` app state. Calls services and is the only thing views mutate. Never named `*Store` unless it is one, so persistence services use names like `ServerConfigFile` or `BridgeKeychain`
- **Controller** (`Controllers/`): AppKit `AppDelegate`, window and view controllers. Owns window, menu, and navigation structure, hosts SwiftUI via `NSHostingController`, injects stores. No business logic
- **View** (`Views/`): SwiftUI leaves. Read stores via `@Environment`, call store methods, keep only ephemeral UI state in `@State` (drafts, hover, focus). Display formatting (status labels, colors) lives here
- Dependencies point one way: Controller → Store → Service → Model, and View → Store → Model. Views never touch services

## Architecture

- No DI container or `.shared` singletons. `AppDelegate` is the composition root and wires everything via constructor injection
- State lives in `@Observable @MainActor` stores (`ServersStore`, `BridgeStore`), owned by `AppDelegate`
- SwiftUI leaves get stores via `.environment(store)` on the `NSHostingController` root and mutate only by calling store methods
- Data flows one way: view → store method → service → events back to the store on the main actor
- The HTTP server pulls a snapshot from the stores per request. Stores don't observe each other
- Servers have an immutable `id: UUID` and a separate editable `slug` used for the `/mcp/<slug>` route
- Add protocols only when a test needs a fake

## Process model

- Each client session (`Mcp-Session-Id`) gets its own stdio process. A separate primary process per server backs the inspector and playground
- Every child is spawned in its own process group through `StdioProcess`. Teardown signals the group, and every child must be reaped with `waitpid`
- Process output and exit reach the main actor in FIFO order (`DispatchQueue.main.async`). Never hop with one unstructured `Task` per line

## Long-running constraints

- Anything that accumulates per server or per session needs a cap in count and in bytes: logs, traffic, sessions, SSE buffers, line buffers
- High-frequency state (logs, traffic, status) lives on the per-server `ServerRuntime`, never in store-level dictionaries, and is batched before it touches observed properties
- No blocking I/O on the main actor

## Changing behavior

- A refactor keeps protocol behavior: timeouts, pagination, error mapping and status codes. Call out any intentional change
- Pure logic (parsers, JSON-RPC wire handling, policies) gets tests in `WarpletBridgeTests`
- Run `mise run build`, `mise run test` and `mise run lint` before finishing
