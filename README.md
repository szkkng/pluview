# pluview

A minimal UI previewer for [CLAP](https://github.com/free-audio/clap) plugins.

pluview loads your plugin and opens its editor in a native window without
processing audio. It lets you quickly iterate on UI elements that don't
depend on audio.

## Requirements

- macOS / Windows
- Zig 0.18.0-dev (see [build.zig.zon](build.zig.zon) for the exact version)

For Zig 0.17.1, use the [zig-0.17.x](https://github.com/szkkng/pluview/tree/zig-0.17.x) branch.

## Build and run

```bash
git clone https://github.com/szkkng/pluview.git
cd pluview
zig build --release=safe
./zig-out/bin/pluview path/to/MyPlugin.clap
```

pluview requires an embeddable editor. It opens the first plugin in a
bundle by default. To open another plugin, pass its ID after the path.
If the ID doesn't match, pluview lists the available plugins.

```bash
./zig-out/bin/pluview path/to/Effects.clap com.example.reverb
```

Use `--state` to save the window position on exit and restore it on launch.
If the plugin supports `clap.state`, its state is saved and restored as well.

```bash
./zig-out/bin/pluview --state MyPlugin.state path/to/MyPlugin.clap
```

If restoring state fails, omit `--state` or use a new file to start fresh.

### Zig build step

If your project uses `zig build`, running pluview as a build step can be
handy.

From your plugin's project root, add pluview as a dependency.

```bash
zig fetch --save git+https://github.com/szkkng/pluview
```

Add a `preview` step to `build.zig`. This example assumes your build
installs the plugin to `zig-out/MyPlugin.clap`.

```zig
const os = b.graph.host.result.os.tag;
if (os == .macos or os == .windows) {
    const pluview = b.dependency("pluview", .{
        .target = b.graph.host,
        .optimize = .safe,
    }).artifact("pluview");

    const preview = b.addRunArtifact(pluview);
    preview.step.dependOn(b.getInstallStep());
    preview.addArgs(&.{ "--state", ".zig-cache/MyPlugin.state" });

    const plugin = b.graph.path(.install_prefix, "MyPlugin.clap");
    if (os == .macos) {
        preview.addDirectoryArg2(plugin, .{});
    } else {
        preview.addFileArg(plugin);
    }
    b.step("preview", "Open the CLAP editor").dependOn(&preview.step);
}
```

Run the new step to rebuild your plugin and open its editor.

```bash
zig build preview
```

## Background

I used to launch a standalone build for most UI checks. When I started
writing my own plugin framework, adding support for a standalone app I
had no plans to ship felt like overkill.

Bitwig Studio was another option. I could reactivate the plugin (`⌥A`)
and reopen its editor (`⌥W`, custom) without touching the mouse. Even so,
repeating those steps after every little UI tweak quickly added up.

All I wanted was a tiny host with minimal dependencies and fast startup.

## License

MIT.
