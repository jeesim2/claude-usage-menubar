# ClaudeUsage

A macOS menu bar app that shows your Claude plan usage limits as three stacked horizontal bars.

<img src="docs/menubar.png" alt="ClaudeUsage menu bar item: three bars and a percentage" width="104">

<img src="docs/menu.png" alt="ClaudeUsage dropdown listing Session, All models and Fable usage" width="532">

- Top to bottom: session (5-hour), all models (weekly), Fable (weekly). All three bars have the same thickness
- Each bar has its own fixed colour: Session yellow, All models white, Fable light blue. The colours were chosen to stay distinguishable with red-green colour vision deficiency
- The percentage of the limit with the highest usage is shown next to the bars, in that limit's colour, with a prefix telling which limit it is: `S` Session, `A` All models, `F` Fable (e.g. `S-87%`)
- Refreshes every 2 minutes and shows when each limit resets
- If the usage endpoint answers HTTP 429 (rate limited), the app waits as long as the server asks and backs off (2, 4, 8 … up to 30 minutes), even across restarts. The last result stays on screen meanwhile
- UI is in Korean when the system language is Korean, English otherwise

## Install

1. Download `ClaudeUsage.dmg` from [Releases](../../releases), open it and drag `ClaudeUsage.app` to Applications
2. The app is not notarized, so the first launch is blocked. Run this in Terminal, then open the app

   ```sh
   xattr -dr com.apple.quarantine /Applications/ClaudeUsage.app
   ```
3. If macOS asks for keychain access, choose "Always Allow"

## Requirements and limitations

- macOS 12 or later (arm64 / x86_64). Tested on macOS 27
- Works only on a Mac that is logged in to Claude Code. It reads the `claudeAiOauth` token from the `Claude Code-credentials` keychain item to query usage, and does not store the token or send it anywhere else
- The usage endpoint (`api.anthropic.com/api/oauth/usage`) is undocumented and may change without notice
- When the token expires the menu shows "Login expired (HTTP 401)". Running Claude Code once renews it
- Not an official Anthropic product

## Build

Requires the Xcode Command Line Tools.

```sh
./build.sh          # creates build/ClaudeUsage.app and build/ClaudeUsage.dmg
```

`build.sh` uses `MacOSX26.5.sdk` by default. To use another SDK: `SDKROOT_OVERRIDE=$(xcrun --show-sdk-path) ./build.sh`.
