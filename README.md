# zimp (Fusion Asset Compiler- IN DEVELOPMENT)

A build-time asset compiler for Zig 0.16 that converts source assets into GPU-optimized binary formats, maintains durable asset identity, and generates the asset manifest the engine resolves assets through at runtime.

Designed for the [Fusion Game Engine](https://github.com/Fusion-Engine) but fully standalone — usable in any Zig project that needs an offline asset pipeline.

## Features

- **Build-time cooking** — converts source assets (glTF/GLB, OBJ, PNG/JPG/HDR, GLSL, TOML materials) into flat binary formats optimized for direct GPU upload.
- **Asset manifest** — project cooks emit `assets.zmanifest`, a deterministic database mapping `AssetId` → source path, cooked path, kind, and content hash. The runtime resolves assets through it instead of hard-coded paths.
- **Project mode** — `zimp cook --project <root>` reads `.fusion/fusion.proj` and derives all directories from the project manifest; no hand-wired source/output paths.
- **SoA mesh layout** — vertex streams stored separately (positions, normals, UVs) so the engine binds only what each render pass needs.
- **Vertex quantization** — octahedral normals (`[2]i16`), `f16` tangents, normalized `u16` UVs, `u16` indices where they fit.
- **Texture classification** — automatic format selection from filename convention (`*_albedo`, `*_normal`, ...) and material slot, for an explicit target profile (`gl41` or `desktop`).
- **Block compression** — built-in BC1, BC3, BC4, BC5, BC6H, and BC7 encoders written in Zig. No external texture tools required.
- **Shader preprocessing** — `#include` resolution and variant expansion; cooked shaders store final GLSL source per stage.
- **glTF material extraction** — materials and embedded images inside `.glb`/`.gltf` are auto-generated as sources under `generated/` (with deterministic derived ids) and cooked in the same run.
- **Incremental builds** — content-hashed `.zcache` with dependency graph tracking. Only re-cooks what changed.
- **Pack archive** — `zimp pack` puts every cooked asset of a project into one `.zpak`: memory-mapped at runtime, looked up by `AssetId` with no parsing, raw entries viewed in place with zero copies, and chunked zstd where it pays.
- **Dual interface** — plugs into `build.zig` as a build step (`addProjectCookStep`) or runs as a standalone CLI.
- **Zero runtime dependencies** — cooked formats are self-contained binary blobs. No third-party parsers at runtime; packs decode with the vendored zstd (`external/zstd`).

## Compiler Overview

```
  ┌─────────────────────────────────────────────────────────────────────┐
  │                          Source Assets                              │
  │      .glb  .gltf  .obj  .png  .jpg  .hdr  .vert  .frag  .zamat      │
  │                                                                     │
  └──────────────────────────────┬──────────────────────────────────────┘
                                 │
                                 ▼
                          ┌────────────┐
                          │  Discover  │  scan dir, hash files, build dependency graph
                          └──────┬─────┘
                                 │
                                 ▼
                          ┌────────────┐
                          │    Cook    │  convert to binary formats (parallel, incremental)
                          └──────┬─────┘
                                 │
                 ┌───────────┬───┴─────┬───────────┐
                 ▼           ▼         ▼           ▼
              .zmesh      .ztex     .zshdr      .zamat
                                 │
                                 ▼ 
                          ┌────────────┐
                          │  Identity  │ write assets.zmanifest
                          └──────┬─────┘
                                 │
                                 ▼
                        assets.zmanifest
                                 │
                                 ▼
                          ┌────────────┐
                          │    Pack    │ zimp pack: one mmappable archive for shipping
                          └──────┬─────┘
                                 │
                                 ▼
                           assets.zpak
```

## Requirements

- Zig 0.16+
- For Slang shaders: `slangc` and `spirv-cross` from the Vulkan SDK (pinned: SDK 1.4.313.0, Slang 2025.7.1). Cooks that compile no Slang need neither. See [Shader tools](#shader-tools).

## Installing

Add zimp as a dependency in your `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/Fusion-Engine/zimp.git
```

Then in your `build.zig`, cook the project as a build step:

```zig
const zimp = @import("zimp");

const zimp_dep = b.dependency("zimp", .{
    .target = target,
    .optimize = .ReleaseFast,
});

// Project root = the directory containing .fusion/fusion.proj.
const cook = zimp.addProjectCookStep(b, zimp_dep, b.path("."));
const cook_step = b.step("cook", "Cook assets with zimp");
cook_step.dependOn(&cook.step);

// Game exe depends on cooked assets
run_cmd.step.dependOn(&cook.step);
```

## Running the CLI

```sh
zig build run -- <command> [flags]
```

### Cook a project (recommended)

Reads `.fusion/fusion.proj`, cooks `assets_dir` into `cooked_assets_dir`, resolves durable ids, and writes `assets.zmanifest`:

```sh
zimp cook --project path/to/project
```

### Cook a bare directory

Directory mode cooks without a project: no identity, no manifest. Useful for ad-hoc conversion; the Fusion runtime requires a manifest and will not load from a dir-mode cook.

```sh
zimp cook --source assets/ --output cooked/

# Force a full recook, ignoring the incremental cache
zimp cook --project . --force

# Cook textures for a specific graphics profile (overrides fusion.proj)
zimp cook --project . --profile desktop

# Use specific shader tools instead of $ZIMP_SLANGC / $ZIMP_SPIRV_CROSS or PATH
zimp cook --project . --slangc ~/vulkan/1.4.313.0/x86_64/bin/slangc --spirv-cross ~/vulkan/1.4.313.0/x86_64/bin/spirv-cross

# Emit machine-readable metrics for CI parsing
zimp cook --source assets/ --output cooked/ --metrics-json
```

### Shader tools

Each tool is chosen on its own, first match wins:

| Tool | Flag | Environment | Default |
| --- | --- | --- | --- |
| `slangc` | `--slangc <path>` | `ZIMP_SLANGC` | `slangc` on PATH |
| `spirv-cross` | `--spirv-cross <path>` | `ZIMP_SPIRV_CROSS` | `spirv-cross` on PATH |

A relative path is resolved against the directory zimp was launched from; a bare name is searched for on PATH. An empty flag or variable is an error. The asset watcher (`WatchHandle.start`) takes the same selection through `WatchOptions.tools`; resolve it from the environment with `ShaderToolchain.resolve(gpa, io, .{ .environment = .fromEnviron(env) })`. On Linux, `slangc` also needs the SDK's `lib` directory on `LD_LIBRARY_PATH` (as the SDK's `setup-env.sh` sets), even when run by absolute path.

### Pack a project for shipping

Packs every asset in the project's `assets.zmanifest` into the manifest's `asset_pack` (default `.fusion/assets.zpak`). Each asset is validated, every reference it holds must resolve inside the pack, and the file is replaced atomically:

```sh
zimp pack --project path/to/project

# Write somewhere else, or trade size for compression time
zimp pack --project . --output build/game.zpak --level 9

# Store every asset raw (zero-copy loads, bigger file)
zimp pack --project . --no-compress

# Pack a directory-mode cook (lists its assets from the cook's .zcache)
zimp pack --source cooked/ --output cooked.zpak
```

An asset is stored zstd-compressed (level 19 by default, in independent 256 KiB frames) only when that saves at least 10% and at least 4 KiB; everything else is stored raw. Smaller savings barely change the IO, but every load would pay to decode.

### Inspect cooked assets

```sh
zimp inspect cooked/monkey.zmesh
zimp inspect cooked/basic.vert.zshdr
zimp inspect cooked/monkey.zamat
zimp inspect cooked/.zcache          # directory mode
zimp inspect .fusion/.zcache         # project mode
zimp inspect .fusion/assets.zpak     # lists every entry and checks that each one loads
```

## Running tests

```sh
zig build test --summary all
```

Tests that run the shader tools skip when the default tools are not installed. Set `ZIMP_REQUIRE_SHADER_TOOLS=1` (as CI does) to make them fail instead. Because those tests depend on PATH and the `ZIMP_*` variables, `zig build test` always reruns the test binary rather than reusing a cached result.

## Durable asset identity

zimp is the source of truth for asset identity (see [`docs/identity.md`](docs/identity.md) for the full rules):

- **`assets.zmanifest`** is generated output (never committed): a deterministic, validated JSON database of every cooked asset. Identical inputs produce byte-identical manifests.
- Ids are resolved by three frozen rules, in order: `generated/**` paths get deterministic derived ids (pure function of the path, no sidecar); an existing sidecar wins; otherwise a fresh UUIDv4 is minted and a sidecar written.
- Duplicate ids (e.g. a file copied together with its sidecar) are a hard cook error naming both paths. Corrupt sidecars are hard errors — zimp never silently re-identifies an asset. Sidecars are flushed only after the manifest write succeeds.

The shared ID types (`Uuid`, `AssetId`, `SceneId`, `SceneEntityId`, `ProjectId`, `ComponentTypeId`, `SchemaId`) live in `zimp.id` as distinct wrapper types, and the project manifest model (`zimp.ProjectManifest`, `zimp.ProjectRoot`) lives in `zimp.project`, so the cooker, runtime, and editor all share one definition.

## Performance stress suite

Run a representative local cook benchmark from the repository root:

```sh
zig build perf -Doptimize=ReleaseFast
```


For a quick smoke run, use:

```sh
zig build perf -Doptimize=ReleaseFast -- --quick
```

See [`scripts/perf/README.md`](scripts/perf/README.md) for the workload and
tuning options. Performance measurement is intentionally local rather than a
CI gate: the suite can be repeated on the same machine with a workload large
enough to expose meaningful changes without noisy hosted-runner comparisons.

## Cooked formats

Every cooked file starts with a 16-byte header (4-byte magic, version, exact
file size, flags) followed by fixed-size `extern struct` tables and 16-byte
aligned data sections. Loading is one read into an aligned buffer (or an
mmap) plus validation; the format views return slices that point straight into
that buffer, with no per-field parsing and no per-stream allocations.

```zig
const zimp = @import("zimp");

var asset = try zimp.runtime.loadFromFile(allocator, io, dir, "meshes/monkey.zmesh");
defer asset.deinit(allocator); // frees the single file buffer

// Or view bytes you already hold (aligned to 16):
const view = try zimp.runtime.viewBytes(bytes, .mesh);
```

At runtime, load by `AssetId` through an `AssetStore`, which reads either the loose cooked directory (editor and dev) or the project's pack (shipping) behind the same API:

```zig
var store = try zimp.runtime.AssetStore.openProject(gpa, io, root_dir, &project_manifest, .pack);
defer store.deinit(io);

const index = store.findKind(.texture, id) orelse return error.AssetNotFound;
var asset = try store.load(gpa, io, index); // thread-safe
defer asset.deinit(gpa); // before store.deinit: pack assets may borrow its mapping
upload(asset.view.texture);
```

### Meshes (`.zmesh`)

Source: `.glb`, `.gltf`, `.obj`

A model container made of one or more transformed mesh parts.
Each part stores SoA vertex streams that are directly uploadable to the GPU:

```zig
const model = asset.view.mesh;
for (0..model.partCount()) |i| {
    const part = model.part(i);
    // part.transform is the glTF node's local-to-model matrix.
    upload(part.mesh.positions, part.mesh.indices_u16, part.mesh.indices_u32);
}
```

| Stream | Type | Notes |
|--------|------|-------|
| Positions | `[3]f32` | Always present |
| Normals | `[2]i16` | Octahedral encoding, reconstruct Z in shader |
| Tangents | `[4]f16` | Optional |
| UV0 | `[2]u16` | Normalized to 0–65535 |
| UV1 | `[2]u16` | Optional second UV set |
| Joint indices | `[4]u16` | For skinned meshes |
| Joint weights | `[4]f16` | For skinned meshes |

Each part includes an AABB bounding box; indices are `u16` when they fit,
`u32` otherwise. glTF scene nodes are traversed from the default scene,
including nested node transforms and repeated mesh instances. Files without a
scene graph import every declared mesh with an identity transform.

The cache checks the magic and version embedded in every cooked output before
accepting a cache hit. When a cooked format version changes, only assets of
that format are recooked.

### Textures (`.ztex`)

Source: `.png`, `.jpg`, `.jpeg`, `.hdr`

Pre-mipmapped and block-compressed. Mip data is stored smallest first, so a partial read gets the low mips, and per-mip dimensions are derived from the base size. The header carries `depth` and `array_layers` so cube, array, and 3D textures fit the same format (the cooker currently only produces 2D). Format is auto-selected by texture classification and the target profile. The profile comes from `--profile`, else `"target_profile"` in `fusion.proj`, else the host (`gl41` on macOS, `desktop` elsewhere). Changing it recooks every texture (and, through the dependency graph, the materials and meshes that reference them).

| Usage | `desktop` (GL 4.2+ / Vulkan) | `gl41` (macOS) | Classification |
|-------|------------------------------|----------------|----------------|
| Color / Albedo (sRGB) | BC7 | BC1, or BC3 if any texel has alpha | `*_albedo.*`, `*_diffuse.*`, `*_basecolor.*` |
| Normal maps | BC5 | BC5 | `*_normal.*`, `*_nrm.*` |
| Roughness / Metallic / AO (packed) | BC7 | BC1, or BC3 if any texel has alpha | `*_orm.*`, `*_rm.*` |
| Single channel (roughness, height, AO) | BC4 | BC4 | `*_roughness.*`, `*_height.*`, `*_ao.*` |
| HDR | BC6H | RGB9_E5 | `.hdr` |

Classification priority: material slot name > filename convention > default (color).

### Shaders (`.zshdr`)

Source: `.vert`, `.frag`, `.comp` (with `.glsl` includes)

Preprocessed GLSL per stage with `#include` resolution and variant expansion; stores final GLSL source text for runtime compilation. One cooked file per stage (`basic.vert.zshdr`, `basic.frag.zshdr`); the runtime links stage pairs into programs.

### Materials (`.zamat`)

Source: `.zamat` (TOML text)

Fixed-layout binary material definitions referencing cooked shaders and textures by `AssetId`: a 64-byte header, then the texture slots (64 B each, sampler state packed into one `u32`), the params (32 B each, value inline), and the required variants, back to back. Uniform, sampler, and variant names are stored only as 64-bit FNV-1a hashes (`zimp.nameHash`), and the runtime looks uniforms up by the same hash. Each table is sorted by hash. The cooker rejects any two distinct shader-visible names whose hashes collide, including the uniforms the runtime looks up by name. The material writer derives the ids from the referenced paths and does not need cooked shader or texture outputs, but the dependency graph still records those logical edges so cache invalidation cascades correctly.

```toml
[material]
shader = "shaders/pbr_standard"

[render_state]
alpha_mode = "solid"
alpha_cutoff = 0.5
double_sided = false
cull_mode = "back"
depth_test = true
depth_write = true
blend_mode = "disabled"

[texture.u_albedo]
path = "textures/brick_albedo.png"

[texture.u_normal_map]
path = "textures/brick_normal.png"

[texture.u_roughness_metallic_map]
path = "textures/brick_rm.png"

[params]
u_uv_scale = [2.0, 2.0]
u_emissive_strength = 0.0
```

`[material]` holds metadata. `shader` is a base path that resolves to `<shader>.vert` and `<shader>.frag`; `[render_state]` stores draw-state such as alpha mode, culling, depth, and blending. Each `[texture.<sampler>]` supplies a texture for the sampler with that exact name; the standard shader uses `u_albedo`, `u_normal_map`, `u_roughness_metallic_map`, `u_ao_map`, and `u_emissive_map`. Custom sampler names work the same way. `[params]` is a flat map from exact shader uniform names to scalar, boolean, vec2, vec3, or vec4 literals. Shader bindings are deliberately not authored in materials.

When `.glb` or `.gltf` files contain materials, zimp auto-generates material source files under `generated/materials/` and embedded image files under `generated/textures/`, then rescans so they cook in the same run. Generated sources get deterministic derived `AssetId`s (a pure function of their path — no sidecars) so regenerating them never changes identity. Hand-written files in `materials/` with the same generated filename take priority and are never overwritten. GLTF PBR fields map to standard slots and uniforms: base color texture to `albedo`, metallic-roughness texture to `roughness_metallic`, normal to `normal`, occlusion to `ao`, emissive texture to `emissive`, and factors to `u_base_color`, `u_metallic`, `u_roughness`, and `u_emissive`.

### Packs (`.zpak`)

Built by `zimp pack`. A 40-byte header, then the payloads, then the table of contents: an entry table sorted by (kind, id), a chunk table, and the entry names (cooked paths, for tools and diagnostics only). Opening a pack is one mmap plus a linear validation of the table; lookup is a binary search inside a kind's range.

- Payloads are the cooked files byte for byte (`none`, viewed in place in the mapping) or one zstd frame per 256 KiB of the asset (`zstd`, decoded into a buffer). Frames decode independently, so a reader can decode just a prefix (texture mips are stored smallest first) or decode frames in parallel.
- Payloads of 64 KiB or more start on a 4 KiB boundary; smaller ones pack at 16 bytes, so many small assets share a page. Kinds are grouped, so all shaders and materials sit together.
- Loads of large payloads ask the kernel to read ahead, and raw entries are faulted in on the loading thread, so whoever touches the asset next (the GL upload) never stalls on the disk.
- Like every cooked format, the table must have exactly the layout the writer produces: entries strictly sorted with unique non-zero ids, each payload exactly where the alignment rule puts it, chunk and name tables exactly filled, nothing trailing. Payloads are validated by their own views when loaded.

## Incremental builds

zimp maintains a `.zcache` file that tracks content hashes and dependency relationships. Project mode stores it at `<project>/.fusion/.zcache`; directory mode stores it inside the selected output directory. This keeps independent projects and output roots from sharing mutable cache state. On subsequent runs, only assets whose source files changed (or whose dependencies changed) are re-cooked. A material that references `brick_normal.png` will automatically re-cook when that texture is modified.

```sh
# First run: cooks everything
zimp cook --project .
# Cooked 47 assets in 3.2s

# Second run: nothing changed
zimp cook --project .
# 0 assets to cook (47 cached)

# After editing brick_normal.png
zimp cook --project .
# Cooked 2 assets in 0.4s (brick_normal.ztex + brick.zamat)
```

Asset identity does not depend on the cache: deleting `.zcache` (or the whole cooked directory and manifest) and recooking reproduces identical `AssetId`s from the committed sidecars.

Cooked paths preserve the source directory structure and replace the source extension. For example, `meshes/characters/hero.glb` becomes `meshes/characters/hero.zmesh`. Shader stage extensions are retained (`shaders/basic.vert` becomes `shaders/basic.vert.zshdr`). This prevents assets in different directories from colliding; two source files in the same directory that would map to one output are rejected during planning.

## Planned

- Audio (`.wav`, `.ogg`) and font (`.ttf`) cooking.
- Skeleton/animation extraction from glTF.
- SPIR-V shader compilation with reflection extraction for a future Vulkan backend.
