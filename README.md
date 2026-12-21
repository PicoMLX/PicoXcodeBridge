# Pico MCP Bridge

Pico MCP Bridge is a macOS menu-bar companion for Pico. It launches local stdio MCP servers and makes them available to Pico over authenticated HTTP on `127.0.0.1`. Xcode is built in. You can enable other servers, including VMPal, Bear and Proxyman, in [server profiles](#additional-server-profiles).

## Install

Download the ZIP from [GitHub releases](https://github.com/PicoMLX/PicoXcodeBridge/releases), unzip it, move **Pico MCP Bridge.app** into **Applications**, and open it.

**Upgrading from Pico Xcode Bridge**

The new name keeps the same signing identity, server profiles and connection settings. Automatic updates may leave the original filename in Applications. For a manual upgrade, quit the old app and replace it with the new one. Keep only one copy running.

If your current version has no **Check for Updates…** command, install the first updater-enabled version this way once. With automatic updates enabled, the app downloads new versions in the background and installs a prepared update when you next quit. Choose **Check for Updates…** in its menu-bar menu to check immediately.

## Why it exists

- **Xcode's MCP server is stdio only.** A client has to launch `xcrun mcpbridge`, which talks to Xcode over XPC. Xcode offers no URL, unlike Keynote, Pages and Numbers.
- **Pico can't launch it.** Pico Server and Pico Studio ship in the Mac App Store, so they're sandboxed. They can't launch `mcpbridge` or reach Xcode's XPC service.
- **The bridge can.** It is a separate app, signed with a Developer ID, notarized, and not sandboxed. It launches one configured stdio server per MCP session and passes JSON-RPC both ways. It never reads or changes tool calls. Xcode still uses `xcrun mcpbridge`.
- **Xcode sees a signed agent.** The bridge is the process that launches `mcpbridge`, so Xcode records it by its signing identifier and team instead of a file hash. The user approves it once, and the approval survives updates.

```
Pico (sandboxed) --HTTP 127.0.0.1:<port>/mcp + bearer token--> Pico MCP Bridge (Developer ID)
                                                                  | one `xcrun mcpbridge` per MCP session
                                                                  v
                                                               Xcode (XPC)
```

## Requirements

- macOS 26 or later. Xcode's `mcpbridge` is built for macOS 26.0.
- For the Xcode connector, use Xcode 26.3 or later, selected with `xcode-select`. The bridge was tested with Xcode 27.2, which lists 54 tools.

## How Pico finds it

Open Pico MCP Bridge on the same Mac as Pico. To connect Xcode, open Xcode as well. In Pico, choose **Add Connector**, select **Xcode**, and save the connection. Pico reads the local address and access token automatically. Check the bridge’s menu-bar status if Pico cannot connect.

At first launch the bridge creates a random token: 32 bytes, base64url, 43 characters. It writes the token, its port and its status to the shared defaults of Pico's app group, `UserDefaults(suiteName: "group.com.starlingprotocol.pico")`.

| Key | Type | Value |
|---|---|---|
| `xcodeBridge.port` | Int | The port on `127.0.0.1`. The endpoint is `http://127.0.0.1:<port>/mcp`. |
| `xcodeBridge.token` | String | The bearer token. Send `Authorization: Bearer <token>` on every request. |
| `xcodeBridge.status` | String | `running`, `stopped` or `failed`. |
| `xcodeBridge.xcode` | String | `reachable`: Xcode is running, as an app or headless. `notRunning`. `unavailable`: no `mcpbridge` in the selected Xcode. |
| `xcodeBridge.updatedAt` | Date | When the bridge last wrote these keys. |

These keys are the contract with Pico; `Discovery` in `Sources/XcodeBridgeCore/Discovery.swift` defines them.

How these values behave:
- **The token stays the same across launches.** Pico saves it when the user connects. It changes only when the user chooses **Reset Token**, which also ends every session. On a 401, Pico should read the token again.
- **The port stays the same where it can.** The bridge tries the port it used last, then 7428 to 7437, then any free port. A port taken by another app therefore doesn't break Pico's saved URL more often than it has to.
- **`status` can be stale.** After a crash or a forced quit, `status` still says `running`. Pico should treat the status as a hint and try to connect.
- **Xcode reachability** refreshes at bridge launch, when the bridge menu opens, when the Xcode app launches or quits, and when an Xcode session starts or a skills export completes. For headless Xcode, the published state reflects the most recent check.

## Additional server profiles

Choose **Open Server Profiles…** in the menu to create and edit:

```
~/Library/Application Support/PicoXcodeBridge/profiles.json
```

The initial file contains disabled examples for Bear and Proxyman. Set `isEnabled` to `true` only for servers you want Pico to use, save, then choose **Reload Server Profiles**. The bridge validates the whole file before replacing its running configuration. An invalid file leaves existing connections unchanged. A successful reload ends current sessions; clients initialize again on the new server. Profiles are also loaded at startup.

For example:

```json
{
  "version": 1,
  "profiles": [
    {
      "id": "bear",
      "name": "Bear",
      "executable": "/Applications/Bear.app/Contents/MacOS/bearcli",
      "arguments": ["mcp-server"],
      "isEnabled": true
    },
    {
      "id": "proxyman",
      "name": "Proxyman",
      "executable": "/Applications/Proxyman.app/Contents/MacOS/mcp-server",
      "arguments": [],
      "isEnabled": false
    }
  ]
}
```

- IDs are unique lowercase ASCII letters, digits, hyphens or underscores, at most 64 characters. `xcode` is reserved.
- Executables use absolute paths. Arguments are passed literally, without a shell. Paths may need adjusting for apps installed outside `/Applications`.
- Each profile's server gets the companion's environment with the `PATH` your shell sets in Terminal. The companion reads it once, with `$SHELL -i -l -c`, when the first profile session starts, and gives up after 5 seconds. A menu-bar app otherwise gets launchd's `/usr/bin:/bin:/usr/sbin:/sbin`, and a server that is a `#!/usr/bin/env node` script, or one that starts `npx` or `uvx`, wouldn't find them. The `executable` itself still needs an absolute path.
- Optional `environment` is a string-to-string dictionary that overrides that environment, including `PATH` if supplied.
- Commands can only be changed in the local file. No HTTP endpoint installs, enables or configures a command. Enabling a profile authorizes launching that configured server when an authenticated client starts an MCP session.
- Nothing downloads npm/Python packages or installs additional applications. For community servers such as Blender or Chrome DevTools, install the server and its runtime separately, then configure their local executable and arguments.
- At most 32 additional profiles are accepted. The existing global session limit applies across all profiles.
- For development, `PICO_MCP_BRIDGE_CONFIG=/absolute/path/profiles.json` selects a separate file without editing the user's configuration.

The Bear and Proxyman commands are documented by their vendors, but their live app integrations have not been tested by this change. Affinity and other apps that serve HTTP directly connect to Pico without this companion; Affinity's legacy SSE support belongs in Pico's client.

### Discovery for multiple profiles

The existing `xcodeBridge.*` keys above are unchanged. The companion additionally writes JSON **Data** under `mcpBridge.discovery` in the same app-group defaults:

```json
{
  "version": 1,
  "port": 7428,
  "token": "<same bearer token as xcodeBridge.token>",
  "status": "running",
  "profiles": [
    {"id": "xcode", "name": "Xcode", "path": "/mcp/xcode"},
    {"id": "bear", "name": "Bear", "path": "/mcp/bear"}
  ]
}
```

Only enabled profiles are published. The manifest contains no executable, arguments or environment. Port changes, token resets and stopped/failed status also update the manifest. `/mcp` remains the legacy alias for Xcode; `/mcp/xcode` reaches the same Xcode sessions. A session created for one profile cannot be used on another profile's route, including for GET streams, notifications or DELETE.

## What the bridge does with MCP

- **Starting a session.** A `POST /mcp` with `initialize` starts a session and its `xcrun mcpbridge` child. The response carries the session's `Mcp-Session-Id`; every later request must send it.
- **Requests.** Every request is answered with an SSE stream (`text/event-stream`). The stream carries each line the child writes for that request, then the response, and then it ends. `notifications/progress` reaches the stream whose request sent the matching `_meta.progressToken`.
  - Xcode sends progress only to clients that ask for it: a 131 s build sent 126 progress notifications.
  - A proxy that answers with plain JSON makes Pico's client time out after 60 s.
- **Notifications and responses from the client.** These are written to the child, and the bridge answers `202 Accepted`. A `notifications/cancelled` also ends the cancelled request's stream, because the child won't answer that request.
- **Other server messages.** `GET /mcp` opens a stream for everything else the child sends: `notifications/tools/list_changed`, logging, and requests to the client. A newer GET stream replaces an older one.
  - While no GET stream is open, these messages go on an open POST stream, which MCP allows.
  - If no stream is open at all, they wait (up to 256) for the next GET stream.
- **`DELETE /mcp`.** Ends the session. The bridge closes the child's stdin, sends SIGTERM if the child is still running two seconds later, and uses SIGKILL after four seconds if it ignores termination.
- **Heartbeats.** Every stream starts with an SSE comment, and every open stream gets another one every 15 s. A session schedules these only while it has open streams.
  - The first comment makes the response headers go out at once.
  - The later ones keep a client's idle timer from firing while Xcode stays silent. For example, `XcodeOpenWorkspace` sent nothing for 64 s while it waited for the user's approval.
  - When a heartbeat can't be written, the bridge knows the client is gone.
- **Limits.**
  - Pico opts into a lease for `/mcp/vmpal` with `Pico-Session-Lease: 1` on initialize. It renews every three seconds with an authenticated `HEAD` on the same route, including that header and the original session ID. After 12 seconds without renewal the bridge ends that session and stops its helper, freeing guest input even if a stream is still open. Other clients and profiles retain the usual idle timeout.
  - A session with no open stream is stopped after 30 minutes without activity. Its idle deadline starts when the last stream closes and renews if the client or child sends a message.
  - At most 8 children run at once. Beyond that, a new session replaces the least recently used idle one; if every session is busy, the bridge answers 503.
  - JSON-RPC batches get 400.
  - A request body may be at most 32 MB.
- **Errors.** If the child exits, its pending requests get a JSON-RPC error with code -32002 that quotes the child's last stderr line. Unknown sessions get 404 with code -32001.

## Which Xcode the bridge reaches

`xcrun mcpbridge` connects to the Xcode that `xcode-select` chose, and Xcode and Xcode-beta share one bundle identifier. Before it starts an Xcode session's child, the bridge checks which copies are running:

- **The selected Xcode is running, or none is.** The bridge leaves the choice to `xcrun`. With no copy running, headless Xcode can still serve the tools.
- **Only other copies are running**, for example Xcode-beta while Xcode.app is selected, or any Xcode while the Command Line Tools are selected. The bridge sets `DEVELOPER_DIR` to the running copy, so `xcrun` runs that copy's own `mcpbridge`, and `MCP_XCODE_PID` to its process. Of several copies, it takes the one launched last. The menu then shows, for example, "Xcode-beta: reachable (not the selected Xcode)".
- **`DEVELOPER_DIR` or `MCP_XCODE_PID` is already set** in the bridge's environment. The bridge doesn't change either one, and the menu doesn't name another copy.

`mcpbridge` serves one of two tool sets, depending on what it connects to:

| Connected to | How | Tools target | Tools only this set lists |
|---|---|---|---|
| Headless Xcode Service | Headless mode on (`sudo xcrun mcp-server enable`), no `MCP_XCODE_PID` | A workspace: `workspaceIdentifier` | `XcodeListWorkspaces`, `XcodeOpenWorkspace`, `XcodeCloseWorkspace`, `XcodeNewProject` |
| The Xcode app | `MCP_XCODE_PID` | A window: `tabIdentifier` | `XcodeListWindows`, `XcodeGetCurrentFile`, `XcodeListNavigatorIssues` |

Xcode 27.2 (`mcpbridge` 25464) lists 54 and 53 tools. Its log names the choice: `Starting bridge (router) … from headless XcodeService` or `Starting bridge (passthrough) … from MCP_XCODE_PID`. Not yet tested: headless mode off and no `MCP_XCODE_PID`, and a Mac with two copies of Xcode.

`MCP_XCODE_SESSION_ID` ("a UUID identifying an Xcode tool session") is left unset. Setting it changed nothing a client can see: the same initialize result and tool list, with the ID only in `mcpbridge`'s log.

## Xcode's skills for Pico

Xcode 27 ships agent skills Apple writes, such as `swiftui-specialist`, `app-intents-specialist`, `swiftui-whats-new-27` and `xctrace`: SKILL.md folders, most with a `references/` folder. `xcrun agent skills export` writes them out; a sandboxed Pico can't run it.

**Export Xcode Skills for Pico** in the menu runs that export (for the same Xcode a session would reach) and puts the skills where Pico reads them:

```
~/Library/Group Containers/group.com.starlingprotocol.pico/XcodeSkills/<skill>/SKILL.md
```

- The folder is the contract with Pico, like the `xcodeBridge.*` keys; `XcodeSkills` in `Sources/XcodeBridgeCore/XcodeSkills.swift` defines it.
- The export goes to a new folder next to `XcodeSkills`, which then replaces it. Pico never reads half an export, skills a newer Xcode dropped go away, and the folder's modification date changes, which tells Pico to read it again. A failed export leaves the previous one.
- It runs only when chosen in the menu. The export needs a running Xcode and launches the selected one if none runs. With Xcode running it takes well under a second; Xcode 27.2 exports 11 skills, about 900 KB.
- The skills come from the user's own Xcode. Neither the bridge nor Pico ships them.

## Security

- **Localhost only.** The bridge listens on `127.0.0.1` and on nothing else.
- **A bearer token on every request.** It's compared in constant time. Missing or wrong: 401.
- **No browsers.** Any request with an `Origin` header gets 403. A `Host` other than `127.0.0.1:<port>` or `localhost:<port>` gets 421, which stops DNS rebinding. Both checks run before the token check, so a web page learns nothing about the token.
- **No new reach.** Everything Xcode does still needs Xcode's own approval of the bridge and of each project folder, and the user can revoke both in Xcode. Pico's approval prompt stays the gate for builds, runs and edits.
- **Where the token lives.** The token is in the app group's container. Apps outside the group get a macOS privacy prompt before they can read it.

## The app

The menu-bar item shows:
- how many additional server profiles are enabled;
- how many of Xcode's skills are exported for Pico;
- whether Xcode is reachable;
- how many clients are connected;
- the port the bridge listens on.

It has these items:
- **Open at Login**, which uses `SMAppService.mainApp`. The first launch from an Applications folder turns it on; builds run from elsewhere never do.
- **Open Server Profiles…** and **Reload Server Profiles**.
- **Export Xcode Skills for Pico**; see [Xcode's skills for Pico](#xcodes-skills-for-pico).
- **Reset Token**, ending sessions across every profile.
- **Open Logs**, which runs `xcrun mcp-server show-logs` and opens the file it writes.
- **Quit**, which stops accepting sessions and waits for the launched server processes to terminate before the app exits.

## Build and test

```bash
swift build
```

```bash
swift test
```

The unit tests launch `FakeMCPServer` (`Tests/FakeMCPServer`) in place of `xcrun mcpbridge` and `xcrun agent skills export`, so they don't need Xcode. They cover routing, the token, Host and Origin checks, SSE forwarding and progress ordering, the GET stream, cancellation, DELETE, the idle timeout, a crashing child, heartbeats, large messages, port fallback, profile routing and isolation, profile configuration validation, versioned discovery, and the skills export.

The integration tests run against the real `xcrun mcpbridge` and `xcrun agent skills export`. They initialize and list tools, and export the skills. None opens a project, so none asks Xcode for approval.

```bash
PICO_XCODE_BRIDGE_INTEGRATION=1 swift test --filter XcodeIntegrationTests
```

## The Xcode project

The menu-bar app is the **Pico MCP Bridge** target in `PicoXcodeBridge.xcodeproj`. Its source, `Info.plist` and entitlements are in `App/`. It links the package's `XcodeBridgeCore` library through a local package reference, so all the bridge code and its tests stay in the package.

To run the app, open `PicoXcodeBridge.xcodeproj` and choose **Product › Run**. To build it from Terminal without signing:

```bash
xcodebuild -project PicoXcodeBridge.xcodeproj -scheme "Pico MCP Bridge" -configuration Release build CODE_SIGNING_ALLOWED=NO
```

For development, `PICO_XCODE_BRIDGE_SUITE=<name>` makes the app write to another defaults suite instead of Pico's group, for example to run a second copy without touching Pico's settings. The scheme defines it, turned off; turn it on under **Product › Scheme › Edit Scheme › Run › Arguments**.

The package and the project each pin the dependency versions: `Package.resolved` for `swift build` and `swift test`, and `PicoXcodeBridge.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` for Xcode. Keep the two the same.

## Release

The target signs automatically with team TPKP4XK352 and the hardened runtime. It isn't sandboxed, and its entitlements hold only the app group `group.com.starlingprotocol.pico`.

1. In **Xcode › Settings › Accounts**, sign in with an Apple Account on team TPKP4XK352.
2. Open `PicoXcodeBridge.xcodeproj`. If this is a new version, set **Version** and **Build** on the target's **General** tab.
3. Choose the **Pico MCP Bridge** scheme and **My Mac** as the destination, then **Product › Archive**.
4. In the Organizer, select the archive and click **Distribute App**. Choose **Direct Distribution**, then **Distribute**. Xcode signs the app with Developer ID, uploads it to Apple's notary service, and staples the ticket once Apple accepts it.
5. When notarization is done, select the archive and click **Export Notarized App**.

**Xcode sets up the signing assets.** The first time Xcode signs the app for the team, on the first Run or the first archive, it registers the App ID `com.starlingprotocol.pico-xcode-bridge` with the app group and creates the provisioning profiles that list the group. Distribute App signs with a cloud-managed Developer ID certificate, so there's no certificate to install. If Xcode says the account can't use one, sign in as the team's Account Holder, or ask the Account Holder for access to cloud-managed Developer ID certificates.

**Builds without the team's profile can't share the app group.** A build signed ad hoc or not at all, such as the `CODE_SIGNING_ALLOWED=NO` build above, has no app-group entitlement. Its defaults go to `~/Library/Preferences` instead of the group container. The bridge works over HTTP, but Pico can't discover it.

### Publish a stable update

1. In the archive steps above, use a numeric marketing version and increment the integer build number, including when rebuilding a release.
2. On the release Mac, locate the `bin` directory in the project's resolved Sparkle artifact (`SourcePackages/artifacts/sparkle/Sparkle/bin`), or use the tools from the matching Sparkle release. The signing account in the login Keychain is `com.starlingprotocol.pico-xcode-bridge`. Keep its backup in the team's private credential store. For a replacement release machine, restore the existing key with Sparkle's `generate_keys --account com.starlingprotocol.pico-xcode-bridge -f <backup-file>`.
3. In an up-to-date worktree, prepare the update in a new directory. The script checks the stapled ticket, Developer ID signature, embedded update key and build number. It signs and verifies the final ZIP and prepares the feed against the existing release history.

   ```sh
   bash scripts/prepare-release.sh "/path/to/export/Pico MCP Bridge.app" "/path/to/Sparkle/bin" "/tmp/PicoMCPBridge-release"
   ```

4. In this repository's GitHub Releases, create a draft for the exact tag printed by the script, targeting the archived commit. Attach the generated ZIP under its original name, add release notes and publish it as a stable release. Keep each published archive immutable. Before promoting its feed, download the asset anonymously from the generated enclosure URL and compare its SHA-256 with the staged ZIP.
5. Copy the staged `appcast.xml` to `updates/appcast.xml`, review the diff, and merge it into `main`. Configure **Settings › Pages › Source › GitHub Actions** once. The **Publish update feed** workflow serves the file at [the stable update URL](https://picomlx.github.io/PicoXcodeBridge/appcast.xml). Its manual dispatch on `main` can publish the initial empty feed or retry a deployment.
6. From a prior updater-enabled build installed in Applications, run **Check for Updates…**, complete the update, and confirm Pico reconnects. Check that existing server profiles load and Xcode retains its approval. Test automatic download separately with an older build and automatic updates enabled. To withdraw an update, revert the feed entry. To repair users who already installed it, publish a higher build number.

### Keep the bundle identifier

Xcode records the approved agent by its signing identifier (`com.starlingprotocol.pico-xcode-bridge`) and team. Changing either makes every user approve the bridge again.

### Not tested yet

These need the team's signing, which the repository's own checks don't use:
- An archive signed with Developer ID, notarized and stapled.
- Xcode's **Always** approval of that build.
- The app group shared between this unsandboxed app and sandboxed Pico.

If the registered group turns out to be a problem, the fallback is a team-prefixed group, `TPKP4XK352.com.starlingprotocol.xcode-bridge`. That needs no profile. The bridge would write its port and token to a file in that group's container.

## Troubleshooting

- **Which Xcode did a session reach?** Watch `mcpbridge`'s log while Pico connects:

  ```bash
  log stream --style compact --predicate 'process == "mcpbridge" AND subsystem == "com.apple.IDEIntelligenceChat"'
  ```

- **Did Xcode ask for an approval, and what did it decide?** Xcode logs its decisions, with the values redacted. The prompts themselves are in Xcode's MCP menu-bar item.

  ```bash
  log stream --level debug --style compact --predicate 'process == "Xcode" OR process == "agentfileaccesssupervisor"'
  ```

- **A headless Xcode Service is running that nobody needs.** `xcrun mcp-server status` shows it, and `xcrun mcp-server stop` ends it. A client starts it when headless mode is on and connects without `MCP_XCODE_PID`.

## Layout

```
Package.swift                    the package: XcodeBridgeCore, FakeMCPServer and the tests
Sources/XcodeBridgeCore/
  BridgeServer.swift   HTTP: routing, the Host, Origin and token checks, SSE responses, ports
  MCPSession.swift     sessions, the child process and the Xcode it reaches, line framing, JSON-RPC routing fields
  Discovery.swift      the legacy and versioned app-group contracts with Pico and the token
  BridgeProfiles.swift locally configured stdio servers, their environment and validation
  XcodeSkills.swift    exporting Xcode's skills to the folder Pico reads
Tests/FakeMCPServer/main.swift   the stdio MCP server and skills exporter the tests launch
Tests/XcodeBridgeCoreTests/      Swift Testing tests
PicoXcodeBridge.xcodeproj        the app target, which links XcodeBridgeCore
App/
  PicoMCPBridgeApp.swift       the menu-bar app
  Info.plist
  PicoXcodeBridge.entitlements   the app group
```

## License

MIT; see `LICENSE`.
