# pluview

A minimal UI previewer for [CLAP](https://github.com/free-audio/clap) plugins.

pluview opens your plugin's editor in a native window without processing
audio. It's designed for quick UI checks on macOS and Windows.

![pluview demo](./demo.gif)

## Usage

```bash
# Open the plugin editor
pluview gain.clap

# Select a plugin by ID
pluview effects.clap com.example.reverb

# Save and restore window position and plugin state (if supported)
pluview --state gain.state gain.clap
```

## Building

Requires Zig 0.18.0-dev. 

```bash
git clone https://github.com/szkkng/pluview.git
cd pluview
zig build --release=safe
./zig-out/bin/pluview --help
```

## Background

I used to rely on standalone builds for quick UI checks. When I started
writing my own plugin framework, adding standalone support just for that
felt like overkill.

Reloading the plugin in Bitwig Studio after every small UI tweak was
tedious, so I built pluview, a tiny host with minimal dependencies and
fast startup.

## License

MIT.
