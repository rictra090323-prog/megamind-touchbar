# Megamind Touch Bar

A Swift Touch Bar panel for the ChatGPT desktop app (`com.openai.codex`). It appears when ChatGPT is in the foreground and provides a focus timer, Codex usage, the Null Signal mascot, and a cooling panel.

## Compatibility

- Build with the Xcode Command Line Tools on a MacBook Pro with a physical Touch Bar.
- The Touch Bar uses private AppKit presentation hooks. The M2 13-inch MacBook Pro (`Mac14,7`) is the tested model. Other Touch Bar models and macOS versions are unverified.
- Manual fan control is optional and limited to `Mac14,7`. Temperature and fan readouts depend on the machine's available sensors.

## Build and run

```sh
bash Sources/build.sh "$PWD/build"
./build/megamind-touchbar --check-features
./build/megamind-touchbar --check-assets
./build/megamind-touchbar --read-cooling
./build/megamind-touchbar
```

Bring ChatGPT to the foreground to see the panel. Press Control-C in Terminal to stop the foreground process. If Megamind is already running as a user LaunchAgent, stop that instance before trying a foreground build.

## Optional fan control

The panel runs without administrator access. To enable **Manuell** and **Auto**, build the helper, then run `bash install-fan.sh "$PWD/build"` as your normal macOS user. The installer prompts locally for administrator access. It refuses to overwrite an existing helper installation.

Choose a speed in **Kylning** and tap **Manuell** to apply it. **FAN** shows measured RPM. **Auto** returns control to macOS. Manual control requires valid telemetry and a live panel process. The helper keeps a short heartbeat timeout and returns control on loss of contact or unsafe readings. If another tool controls the fan, return it to Auto there before starting a Megamind session.

To remove the optional helper installed by this repository, first choose **Auto** and confirm the panel shows Auto, then run `bash install-fan.sh --uninstall`.

## License

[MIT](LICENSE)
