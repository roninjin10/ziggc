# VibeLang Zig pilot for ziggc

The [manifest](../vibelang-zig.json) describes one region on [the baseline](https://github.com/roninjin10/ziggc/tree/fac3a34d8e894644dc2824a9f83e3e97c101a211). Each declaration expands into the existing Zig at the specified lines. This is an opt-in experiment. The ordinary build still uses the tracked Zig directly.

The first declaration in [expose.vzig](expose.vzig) is `expose init`. Its layout and field checks come from the form in the manifest.

## Reproduce

Use Python 3.9+ and a checkout of [VibeLang Zig at 41eb0f7f](https://github.com/smithersai/vibelang-zig/tree/41eb0f7f1dfc2427eae6dc1be5583203c5cd0396). Access to the toolkit is required. Set `KIT` to that checkout and run these commands at the root of this project.

```sh
export PYTHONPATH="$KIT"
python3 -m vibelang_zig check vibelang-zig.json
python3 -m vibelang_zig recover vibelang-zig.json
python3 -m vibelang_zig render vibelang-zig.json src/root.zig | cmp - src/root.zig
(cd "$KIT" && npm ci --ignore-scripts)
python3 -m vibelang_zig measure vibelang-zig.json | node "$KIT/count.cjs"
```

## Evidence

- `src/root.zig` passed Zig 0.17.1 `ast-check`.

Both forward and reverse passes reproduced the sampled code byte for byte. A repeat pass gave the same declarations. The checks cover syntax and generation. Run the normal project tests before switching a build to generated code.

| o200k_base tokens | Raw | Without source comments |
| --- | ---: | ---: |
| Original regions | 68 | 68 |
| Unique declaration files | 38 | 38 |
| Project manifest | 119 | 119 |

The authored input including the manifest uses **89 more tokens**. Counts use js-tiktoken 1.0.21. They exclude these notes, tooling, prompts and generated output. Checking both representations into this branch increases repository size.

## Checks and next test

- Forms with uniqueness checks — expose.
- Reference checks — No cross-form links declared.

Compile a downstream example using each re-export. Explicit renames need a distinct form.

To roll back the experiment, remove `vibelang-zig.json` and this pilot directory. No project build changes are needed.
