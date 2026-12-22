# Unreal level translators

When importing a `.umap`, the map importer of the `unreal` plugin (`Unreal_Maps`) writes the scene
with what Mirai translates itself (meshes, lights, cameras, sky, text;
[levels to scenes](unreal.md#levels-to-scene-scene)) and leaves the actors of optional domains to
the translators of `unreal_*` bridge plugins. Each bridge is automatic (`automatic: true`),
editor-only, and depends on `unreal` and on the plugin it translates to: a project that has both
gets it without declaring it.

## The contract

`unreal_scene.Translator_Provider` is an Editor storage whose only field gives the translators its
plugin can write; when importing a map, `map_prepare` collects those of all plugins in the current
library (`editor.provided_all`).

- A `Translator` names native classes (from any `/Script` package, such as `Landscape` or
  `InstancedFoliageActor`), and its `translate(c, actors)` receives their actors one scene at a
  time: the map's and the section of each World Partition cell (`c.section`, `section_origin`). It
  returns how many it translated and warns about the rest. The importer does not translate the
  actors a translator takes. With `root`, those of all cells go to the map's scene, because what it
  writes loads only by distance (terrain, by pages). With `instanced` it also receives, after the
  actors, the instanced components (`ISM`, `HISM`, foliage) shown by the scene's actors
  (`c.instanced`), even with no actors: their instances are never one entity each. With
  `map_scene` it is called for the map's scene even without actors of its classes there, for what
  it makes of those of others (the grass of a landscape). `tally` counts what it says about each
  scene and the level warns once.
- One with `component` instead of `translate` names component classes: `component(c, a, k, e)`
  adds to the entity `e` that the importer made from component `k` of actor `a`. For a class the
  importer translates (`StaticMeshComponent`), the importer still writes what it shows and the
  plugin adds what it knows (collision); for one it does not (the `NiagaraComponent` of a
  Blueprint), the entity belongs to the plugin alone.
- A texture that a plugin system writes at runtime is read by materials by UV instead of an image
  ([materials](unreal.md#translation)): the translator adds it with `texture_read_add` (the render
  target a component gives) for the materials the level stores, and the provider gives the fixed
  ones in `reads` (a texture parameter by name); the `unreal` plugin passes them to every Unreal
  import: a map's and a package's, such as a model.
- The `Context` gives the level document (`c.d`), the level's package and texture library (`c.lib`,
  `decoder`), `mesh_import`, `material_import` and `mesh_renderer` (the mesh and the materials of a
  component's slots) by Unreal object path, `mesh_body` (the collision of a `StaticMesh`'s
  `BodySetup`: simple shapes in imported-mesh space, `CollisionTraceFlag` and the profile of its
  `DefaultInstance`), `layer_materials` (layers of a Landscape material), `landscape_grass` (its
  grass), `asset_place` and `asset_write` (the id, file and `Import_Info` of a level asset, in the
  folder of the map's import), `entity_make` (at the root of a section, where the world transform
  puts it), `actor_entity`, `actor_key` and `component_set` (the scene), and `warn`.
- A bridge is declared like any editor plugin: a storage with the provider and its default
  (`Terrain_Unreal`, `Foliage_Unreal`, `Physics_Unreal`, `Cloth_Unreal`, `Shapes_Unreal`,
  `Fog_Unreal`, `Lens_Unreal`, `Navigation_Unreal`, `Vfx_Unreal`, `Fluids_Unreal`). Without the
  bridge for a class, its actors are warnings saying which plugin to enable.

## Terrain (`unreal_terrain`)

Landscape, LandscapeProxy and LandscapeStreamingProxy, in the map's scene (`root`).
`landscape_terrain` (`landscape.odin`) writes into a Heightfield source what
[`landscape`](unreal.md#landscape-landscape) gives and returns the transform of the entity that
shows it.

- Heights, spacing and holes pass through unchanged; `chunk_cells` is the Unreal subsection unless
  the options say otherwise. Cells are square: a landscape scaled differently in X than in Y is the
  grid of its X scale on an entity stretched sideways (the transform's x scale), which drawing,
  collision and residency already compose.
- The layers are every paint layer, in the landscape's order, up to `LAYERS_MAX`; past it, those
  with the most total weight. Each of the others adds its weight to
  the kept layer it overlaps most (the sum of the minimums of their per-sample weights; with no
  overlap, the one with the most weight): an edge between two layers stays an edge and each sample
  keeps its whole weight. A sample with no weight goes to the first layer.
- Each layer's material is the `.mat` the caller gives per Unreal layer; `folded` says which layer
  each one went to.
- **When importing a level**, the `Terrain_Unreal` translator writes each landscape (the actor and
  its proxies of one `LandscapeGuid`) as a `.terrain` in the folder of the map's import with its
  `Import_Info`, shown by an entity labeled with the actor. The layers take the materials of the
  landscape material's layers, by name; a material without layers, which blends with its own splat
  maps, is slot 0. The whole material, translated as the program that blends the source's layers
  (`landscape_mapping`: each one's Unreal layer and the landscape coordinates from the world), is
  its `layers_material`; if it gives no program, the layers blend their materials with a warning.
  The layers and whole materials of each landscape are a single import of the material's package
  (`layer_materials`).

## Foliage (`unreal_foliage`)

InstancedFoliageActor, with the components that draw its ISM actor types, and the instanced
components of each scene. `foliage.odin` places artist-placed foliage instances as entities under a
`Foliage` group at the scene origin, and `grass.odin` writes procedural landscape grass as a `.pcg`
source with `Pcg_Graph`, `Volume` and `Foliage`.

- **InstancedFoliageActor** (`foliage_collect`): each valid instance of a static mesh type becomes a
  child entity under `Foliage` with exact 3D `Transform`, `Mesh_Renderer` with the slot material
  overrides of the component that draws the type, `Foliage_Sway` when those materials sway in the
  wind, and a box `Collider` of the mesh bounds when colliding. An actor type
  is not collected: its actors are level actors, which the scene translates like the others (an
  instance without its actor is a warning). An ISM actors type's drawing components
  (`Foliage.components`) are collected like the instanced components below.
- **Instanced components** (`instanced_collect`): `InstancedStaticMeshComponent`, the hierarchical
  one and the foliage one, also those baked by PCG and by packed level actors. Each valid instance
  becomes a child entity under `Foliage` with its mesh, slot material overrides, per-instance custom
  data material variants (`PerInstanceSMCustomData`), shadows, `Foliage_Sway`, and box `Collider`
  when colliding. A `StaticMeshComponent` whose materials sway in the wind stays its entity, with
  its transform and collision, and gets a `Foliage_Sway` of the wind they give (`mesh_sway`).
- **Wind** (`wind.odin`). Unreal sways foliage with the `WorldPositionOffset` of its materials,
  Mirai with the wind of each type where a `Wind` blows and the flutter of its leaves on top.
  `material.offset_read` tells wind (it moves with time and a function or parameter that feeds it is
  named for the wind) from another motion and from a shape, and measures what it moves vertices of
  each section of the mesh by (`material.Offset_Reach`): what moves a vertex slower than
  `material.OFFSET_SLOW` is its sway, the length of its path along the line it moves along, so what
  it leans a vertex one way all the time is no sway; what moves it faster about that is its flutter.
  The type sways by the rigid bend whose swing best matches the sways in least squares
  (`sum(S*h)/sum(h*h)`, `h` the height above the pivot), and its wind is what sways it that far,
  from its least lean to its peak, in a `Wind` of `volume.WIND_DEFAULT`; its `flutter` is what
  flutters the leaves of the sections that flutter (`material.offset_flutters`) as far on average in
  that `Wind`. The mesh import gives those leaves their green: a mesh whose sections flutter apart
  carries green 0 on the sections that do not, those a program shows (`model/flutter.odin`). Those
  materials are what says the air moves (Unreal sways foliage by them, with the wind parameters they
  read): the scene of the map gets a `Wind` of that speed, the way and the pace the foliage sways
  at, each type counting by its instances times how much it is moved (a forest leads its grass);
  when they say neither way nor pace, no `Wind` is added and the import says so. A sway that cannot
  be measured is Mirai's default wind. Warnings: an offset that is not wind (it stands still),
  per-vertex weights (vertex colors, uv: Mirai bends the whole plant by height), gusts drawn by a
  texture, and the way and pace of each material (Mirai's wind has one of each where it blows).
- **Cull distances.** Unreal fades an instance between its start and end cull distances only in
  a material that reads `PerInstanceFadeAmount`; otherwise it draws whole up to the end and is
  gone there. Every grass layer starts its fade at its cull distance.
- A zero, negative or out-of-range scale drops an instance (`dropped`). A material the level stores
  inside an actor is written on request (`instanced_material`), because no entity takes it when the
  level ends; the instances of each set of per-instance floats (`PerInstanceSMCustomData`) share a
  batch showing the variant, with those values, of the materials that read them.
- **Landscape grass** (`grass_add`, `grass.odin`): in the map's scene, each variety of each grass
  type of a landscape material ([grass](unreal.md#translation)) is a `Scatter` layer of `Grass.pcg`
  (`Micro` tier on the GPU when `casts_shadow` is false, `Meso` tier when true), its `ground_rule`
  on the terrain layers (by material) whose paint layers its input reads, at most
  `GROUND_RULE_LAYERS` of most coverage, on the slopes and from the least weight the input fits, as
  dense as they weigh or `whole` as it fits, its height Unreal's Z over the mean scale across (a
  layer sizes its height times the scale across; Unreal draws Z apart from X). A fit more than
  `FIT_NOTED` off is a
  warning with its slopes, weight and error; an input that reads what a rule does not see (time,
  the camera, noise) grows as densely as its layers alone. Equal varieties across landscapes of
  one material are one layer, bounded by a box `Volume` over the growing quads on a `Grass` entity
  with `Pcg_Graph` and `Foliage`.

## Physics (`unreal_physics`)

- `BlockingVolume` of a `CubeBuilder`: a static box of its size.
- Each `StaticMeshComponent`: the collision of its mesh's `BodySetup` (`mesh_body`), if its
  `BodyInstance` collides (`level.component_collision`): except with the `NoCollision` profile, an
  overlap one (`Overlap*`, `Trigger`, `UI`) or `CollisionEnabled` set to `NoCollision`; with no
  stored `BodyInstance`, Unreal's `BlockAllDynamic`, and with `bUseDefaultCollision`, the mesh's
  profile. The instances of an instanced component are foliage, which collides by its types
  ([foliage](#foliage-unreal_foliage)).
  - Only boxes, spheres and capsules of `AggGeom`: colliders of child entities where they are in
    the mesh.
  - With a convex, or without simple shapes, or with `CTF_UseComplexAsSimple`: an `Auto` collider,
    which takes the colliders the imported mesh stores, each shape as authored; a mesh that stores
    none collides with its triangles, or with convex pieces of them when it simulates.
  - `bSimulatePhysics` gives a dynamic `Rigid_Body`.

## Cloth (`unreal_cloth`)

Bridges `unreal` with Mirai's `cloth` plugin (`automatic: true`, editor-only).

- `SkeletalMeshComponent` (`Cloth_Unreal`): reads `MeshClothingAssets` (`UClothingAssetCommon`:
  `LodData[0].PhysicalMeshData` vertices, normals, indices and `WeightMaps`, `ClothConfigs`
  `ChaosClothConfig` / `ChaosClothSharedSimConfig` / `ClothConfigNv`, and `PhysicsAsset`
  `SkeletalBodySetups` spheres and capsules), writes the single-sheet simulation proxy as a native
  `.mesh` asset with normalized `MaxDistance` encoded in vertex color R and A (`Has_Colors`), and
  attaches `Cloth` (`proxy`, `weight_mode = .Vertex_Color_A`, `max_distance`, damping, drag, lift,
  stiffness, backstop) and bone-local `Cloth_Colliders` mapped to the skeleton's joint indices.
- Cooked bridge (`decode/cooked.odin`): consumes `ue5parse cloth` JSON (`ue5parse.cloth/1`) and
  produces the same native proxy `.mesh`, `Cloth`, and bone-local `Cloth_Colliders`.

## Spline meshes (`unreal_shapes`)

A `SplineMeshComponent` is the entity of a `StaticMeshComponent` (its mesh and the materials of
its slots) with a `Bend` of `shapes` (`spline_bend`), which draws the same shape: the curve of its
`SplineParams` (`level.spline_mesh_of`) and its `SplineUpDir` in Mirai's space, positions,
tangents, offsets and `SplineBoundaryMin` and `Max` in metres, roll and scale as they are,
`bSmoothInterpRollScale` as `smooth`. Its `ForwardAxis` gives the axis of the mesh along the curve
and the one along its up, both as the import turns Unreal's: X is -Z and Y, Y is X and -Z, Z is Y
and X. It collides where its `BodyInstance` does, as above but with `NoCollision` when it stores
none (the profile of a spline mesh), with an `External` collider: the child of the `Bend`
collides with the collision of its mesh bent. Without the bridge a spline mesh is left out with a
warning that names `shapes`. Mirrored scales reverse the winding of the shared mesh, so the
bridge reports them and leaves that mesh straight.

## Fog (`unreal_fog`)

`ExponentialHeightFog` is a fog in the box of what the level shows (the bounds of its actors),
since a Mirai fog fills a bounded `Volume` and the haze past it is the air of the `Sky`. Its
`base` is the bottom of the level's landscape when it lies under the actor, else the actor's
height, with Unreal's density there: over it it thins by its falloff, under it it holds
(Unreal's grows without end, a warning), so a view on the ground sees Unreal's density. Its
`SecondFogData` is another one in the same box from the actor raised by the offset, its base
taken the same way. Unreal draws only
the first of a scene, and the others are a warning.

- When `bEnableVolumetricFog` is set, the fog translates directly to Mirai's volumetric medium:
  `VolumetricFogAlbedo` becomes `color` (clamped to `[0, 1]`),
  `VolumetricFogScatteringDistribution` becomes `anisotropy`, `FogDensity` (including
  `SecondFogData`) is scaled by Unreal's volumetric match factor and `VolumetricFogExtinctionScale`
  (`density * 0.05 * scale` per metre), `VolumetricFogStartDistance` becomes `start_distance` in
  metres (clamped to zero), and `VolumetricFogEmissive` (`* 0.01` nits/m) becomes
  `glow` divided by base density so emission per metre matches at the base (`SecondFogData` does
  not double-count emissive). Past `VolumetricFogDistance` from `VolumetricFogStartDistance` (and
  at least `StartDistance`), an overriding `Fog_Volume` switches to height fog with
  `fog_density_rate`, black `color`, and `FogInscatteringLuminance` (plus atmosphere sky) as
  `glow` (plus a second height-fog volume when `SecondFogData` is set).
- Without `bEnableVolumetricFog`, its inscattering luminance (`FogInscatteringLuminance`, or
  `FogInscatteringColor` in older packages) is the `glow`; under a `SkyAtmosphere` it also adds
  the distant sky light (`unreal_scene.fog_sky`), `FogDensity` becomes the extinction its light
  shows (`/ 10 * ln2 * ln2` per metre: its line integral carries ln 2 once more),
  `FogHeightFalloff` the falloff in powers of e (`/ 10 * ln2`), `StartDistance` becomes
  `start_distance` in metres (clamped to zero), and `color` stays black with `anisotropy` 0, so
  neither the sky nor the lights of the scene scatter in it, as none reaches Unreal's height fog.
- What Mirai does not draw is a warning: the lobe Unreal adds around its sun
  (`DirectionalInscatteringLuminance` + `DirectionalInscatteringExponent`), left out; its cubemap
  colors and what else depends on the eye (`EndDistance`, `FogCutoffDistance`, `FogMaxOpacity`).

## Lens (`unreal_lens`)

It takes `PostProcessVolume` and the scene of the map (`map_scene`): the importer's
`post_process_add` makes each volume the entity of its `View_Volume` with its zone and `Volume`
(`lens`: also when it overrides only `LENS_SETTINGS`), and `post_process_base` the entity of the
look where no volume is. The bridge adds there a `Lens_Volume` of the same zone, for a volume when
it overrides some of the lens: its settings as Unreal blends them (`post_real`, `post_vector`), what
it overrides over the unbound volumes below it and the project's defaults (`BloomIntensity` 0.675
unless `r.DefaultFeature.Bloom` is off, `VignetteIntensity` 0.4).

- Bloom: Unreal's standard bloom adds to the image each of its six levels by its tint and a sixth
  of `BloomIntensity` × `BloomGaussianIntensity`, k of the light in all; the lens's `bloom` is the
  share of the image that is its blur, k/(1+k). A tint counts by its luminance and a colored one
  is a warning; the convolution bloom (`BM_FFT`) is a warning and is not translated.
- Vignette: Unreal darkens by cos⁴ of an angle whose tangent is `VignetteIntensity` times the
  distance from the center, the same at the corners of any view; the lens takes a share of the cos⁴
  falloff of the angles of its view. The share darkens the corners of Unreal's default view (90°
  across, 16:9) as Unreal does, at most the whole falloff, with a warning beyond.
- Threshold, sizes, dirt mask and the rest of the lens settings have no equivalent and are in the
  importer's warning.

## Navigation (`unreal_navigation`)

- `NavMeshBoundsVolume` is a `Nav_Bounds` in a box `Volume` of the size of its `CubeBuilder`.
- `NavModifierVolume` is a `Nav_Area` in a box `Volume` of that size: `NavArea_Null` (the one
  that names no area), `NavArea_Obstacle` and `NavArea_LowHeight` block, `NavArea_Default` walks,
  and any other area walks with a warning to declare it.
- `NavLinkProxy` gives a `Jump` `Nav_Link` per point link, from `Left` to `Right` in the actor's
  frame, two-way or one-way; its smart link, if relevant, gives a `Door` one that the game crosses.
  What it requires comes from its geometry, like any manual link.
- `RecastNavMesh` is a warning with its agent: meshes come from collision, for the classes of
  `Navigation_Settings`.

## Particles (`unreal_vfx`)

Translates `Emitter` (Cascade) and `NiagaraActor` actors, and the `ParticleSystemComponent` and
`NiagaraComponent` of other actors (a Blueprint), into `.particle` effects of the `vfx` plugin.
Its Editor and Shaders parts bring `shaders/niagara.slang`, the prelude of the translated programs,
which uses `shaders/unreal_noise.slang`.

- Each emitter of a system is a `.particle` in the folder of the map's import, written once per
  system; an actor (or component) is an entity with a `Particle_Emitter` (`bAutoActivate` is
  `active`), or a group with one per emitter.
- **Cascade** (`unreal_cascade.odin`). The modules of the first LOD. A distribution is the table
  the package baked from it, which is what Unreal samples as particles run (a value, a range, or
  entries over the time it is sampled at), else its object (constant, uniform or curve).
  Centimeters and Z up become meters and Y up; a color above one gives its peak to `intensity`;
  `EmitterLoops` other than zero is an effect that does not repeat; a burst fires at its `Time` in
  seconds. A particle without a lifetime module, or whose lifetime is 0, never dies in Unreal: it
  takes `UNENDING_SECONDS` and the effect keeps room for every birth of its cycle (a cycle that
  repeats is a warning). Each step Unreal starts a particle again from the size and color it was
  born with and runs its modules in order: a color over life replaces the start color, and the
  color and size scales multiply, at the keys of all. A sprite takes the height of its `StartSize`
  only with a `PSA_Rectangle` or `PSA_Velocity` `ScreenAlignment`; Unreal draws the others square,
  and so does the effect. What an effect cannot hold (a delay or
  origin, a duration range, a rate that changes along the cycle, sub-images at random or held on
  the first, a cone along another axis, an orbit) is a warning that names the module.
- **Niagara** (`unreal_niagara.odin`). What the editor stores of the modules' inputs
  (`RapidIterationParameters` of their scripts, by `Module.Input`), the baked curves of their data
  interfaces and their renderers (sprite, ribbon and mesh). The modes (`Lifetime Mode`,
  `Sprite Size Mode`, `Shape Primitive`, `Velocity Mode`, `Loop Behavior`...) are static switches:
  the value of each is in the input pins of its function node in the emitter graph
  (`unreal.graph_node_pins`), and a `/Niagara` enum gives the name the editor shows
  (`unreal.user_enum_entries`), which is what selects: the `NewEnumeratorN` are not values. The
  stored values of the other branches do not count. Only a module whose graph lacks the switch
  (saved before the module had it) takes the range and warns. What dynamic inputs wire is not read.
- **Lightweight emitters** (`NiagaraStatelessEmitter`, `unreal_niagara_stateless.odin`): their
  cycle, spawns and module properties, without scripts. A distribution is a constant or a range
  (`Min`, `Max`), or values along the lifetime (`Values` over `ValuesTimeRange`); what the package
  omits is the module constructor's; one bound to a `User.` parameter takes the value the system
  stores (`ExposedParameters`). Each module is effect fields; `RotateAroundPoint` runs `Orbit` and
  `Scale*SizeBySpeed`, `Speed_Size`, and an effect runs a single program: the second is a warning.
  Those that make no sense in Mirai (offset toward the camera, per-particle material parameters,
  decals, owner scale) are warned per class with the reason.
- The emitter's material is the translation of Unreal's (its `BlendMode` gives `blend`, including
  `Additive` and `Multiply`, and the `Unlit` model, `lit`, the closest instance that overrides them
  first). A translucent one that refracts (its `Refraction` connected or `bUsesDistortion`, its
  method not `RM_None`) is `Distort`, by 0.88 m per unit of a constant or parameter refraction above
  one, else Mirai's default; a mesh keeps its blend and warns. A texture parameter of motion vectors
  (`motionvec`, `flipbookmotion` in its name) is `flipbook_motion`, a `.tex` of two linear channels,
  with the `motion` strength parameter as `flipbook_motion_scale` (a warning without it), on a
  flipbook whose sub-images blend (`bSubImageBlend`, a Cascade `_Blend` interpolation). A Niagara
  sprite's `Custom` cutout is its `cutout`; non-uniform sprite/mesh sizes go into
  `scale`, ribbon `TilingLength` into `ribbon_tile`, mesh facing into `facing`, and up to
  `PARTICLE_MESHES` meshes are imported. What Mirai lacks (modules, renderers, approximated lights)
  is an emitter warning. The `DynamicMaterialParameter` (and `1` to `3`) stored by the particles of
  a compiled emitter are the data `render` gives the material of its sprites, the index of each
  being that of the `DynamicParameter` that reads them; its `MaterialRandom` is the random value
  `ParticleRandom` reads, 0 if the emitter does not store it, as in Unreal.
- A mesh data interface (`StaticMesh`, `SkeletalMesh`) that the component points at a level actor
  (`SoftSourceActor`, also that of a `User.` parameter) is the surface of that actor's entity, by
  the name of its object with its number (`Statue_2`): the posed skin of a skeleton moved by its
  `Animation`.
- A particle of Mirai glows by its emission and is not a light: a Cascade light module, a Niagara
  light renderer and a lightweight `LightAttributes` are warnings of the emitter.
- **Compiled Niagara.** An emitter whose scripts store the HLSL Niagara generated is a Vfx program
  of the project's shaders, with `niagara.slang` and what it includes beside it, named by the
  effect. `niagara_program.odin` builds the frame and
  `niagara.slang` is its prelude (Unreal space, random numbers, ids). The system scripts
  give each emitter's state and its births (`//! births`); each data interface is a body over the
  Vfx resources (`niagara_interfaces.odin`, `niagara_grids.odin`, `niagara_particles.odin`). A data
  interface is the symbol the HLSL calls it by: its name with the dots as `_`, or without them in a
  save before UE5. What a function does not translate gives zero and a warning that names it; an
  interface the scripts never call warns of nothing. A 2D grid or render target is flat along y,
  like a world texture: its cell (x, y) is the grid's (x, 0, y), and the bodies and thread of its
  stages give the script Niagara's order. A `Texture` or `VectorField` is written as a `.tex`
  texture parameter (`//! parameter ... {"kind":"texture"}`) sampled with `mirai_vfx_texture`
  (`niagara_textures.odin`, `niagara_vector_fields.odin`). Each part writes only what its frame
  reaches from the functions it calls (functions, structs, statics, data interfaces and engine
  parameters its code reads, `hlsl_reached`).
- **Events, cross-emitter reads and GPU data channels.** Mirai VFX v9 has no cross-emitter
  `ParticleRead` or GPU data-channel resources: scripts that write events, event handlers, or data
  interfaces that read another emitter or a Niagara data channel emit a warning pointing to
  `sub_particle` triggers or `core.Births` + `Particle_Channel`.
- **Component render targets.** A 2D render target whose `RenderTargetUserParameter` names a
  parameter to which the component gives a `TextureRenderTarget2D` (`InstanceParameterOverrides`)
  is a grid with `Particle_World_Texture`: the materials the level stores that sample that texture
  read it by UV (Vfx's world textures), with `texture_read_add`.
- **VM bytecode.** A CPU or system script from a 5.8 or later save stores only VectorVM bytecode:
  `niagara_vm.odin` decompiles it to the text the translator writes for the VM and the rest takes
  it as the HLSL of an earlier save. The registers of a data set are the components of its
  variables (`Attributes`; in a system script, data set 1 is its instance's parameters), in order
  and by register type; a constant is a byte of its table: the engine parameter structs, its
  external parameters (twice, `PREV_`, if the emitter interpolates the spawn) and its literals,
  which stay as bits. A data interface function takes the signature its compilation registered. The
  decompiled spawn of an interpolating emitter already runs its update, as in the VM: update does
  not run on that step's newborns. An operation it does not know rejects the script with a warning;
  what it cannot place (events from other emitters, a constant outside the table) reads zero and
  warns.

## Fluids (`unreal_fluids`)

The bridge uses the world texture API of `vfx`. The project supplies the simulation and exposes
layer 0 as a world texture named `fluid`. The provider supplies only material reads. FluidNinja's
output materials (`M_NinjaOutput_*` and their instances) are imported as programs that read the
fluid: the `VelocityDensityBuffer` that their Blueprints give them at runtime is layer 0 of the
`fluid` grid read by UV (`fluids_unreal_default`). FluidNinja lays out its simulation along
Unreal's X and Y: `fluid_ninja_buffer` (the bridge's `shaders/fluid_ninja.slang`) reads the rotated
texture, u along Mirai's -z and v along its x, and gives the velocity in u and v. With
`ForceLocalSpace` at 0 the material computes its UV from `TraceMeshPosDouble` and `TraceMeshSize`,
the area the Blueprint simulates; at 1, those of the mesh. `PressureDivergenceBuffer` and
`PaintBuffer` have no read: a world texture is a single layer.

## Verification

- Tests of `plugins/unreal_terrain/editor`:
  `a_landscape_becomes_a_heightfield_with_every_layer_up_to_the_most_a_source_holds`,
  `the_landscape_of_an_unreal_level_is_a_terrain_of_its_scene`,
  `a_landscape_maps_the_world_to_its_coordinates_and_its_layers_to_those_of_the_terrain` and
  `a_landscape_of_unequal_scales_is_a_square_heightfield_on_a_stretched_entity`.
- Tests of `plugins/unreal_foliage/editor`:
  `unreal_foliage_collects_placed_static_mesh_instances_with_exact_scale_and_bounds`,
  `instanced_components_collect_materials_bounds_and_transforms_from_origin`,
  `unreal_foliage_of_actors_adds_only_its_static_mesh_types`,
  `a_placed_mesh_that_sways_stays_an_entity_with_the_wind_of_its_mesh` and
  `landscape_grass_is_a_pcg_layer_on_its_terrain_layer_with_tight_bounds`; the
  grass of a material, `a_grass_output_gives_each_grass_type_its_layers_rule_and_varieties` of
  `editor/material`.
- Tests of `plugins/unreal_physics/editor`:
  `a_blocking_volume_of_an_unreal_level_is_a_static_box`.
- Tests of `plugins/unreal_shapes/editor`:
  `a_spline_mesh_of_unreal_bends_its_mesh_where_unreal_does` (against Unreal's definition of the
  curve, for each forward axis) and `the_spline_meshes_of_an_unreal_level_bend_their_meshes`.
- Tests of `plugins/unreal_fog/editor`:
  `the_height_fog_of_an_unreal_level_fills_its_box_with_its_density_and_glow`,
  `under_a_sky_atmosphere_the_height_fog_glows_with_the_light_of_its_sky`.
- Tests of `plugins/unreal_lens/editor`:
  `the_bloom_and_vignette_of_an_unreal_post_process_volume_are_a_lens_volume`; the importer's
  part and the warning without the bridge,
  `a_post_process_volume_overrides_unreals_defaults_over_the_volumes_below_it` and
  `a_level_without_post_process_volumes_has_unreals_default_look` and
  `the_post_process_of_a_level_without_its_project_takes_the_defaults_of_a_new_unreal_project` of
  `editor/scene`.
- Tests of `plugins/unreal_navigation/editor`:
  `the_navigation_actors_of_an_unreal_level_are_bounds_areas_and_links`.
- Tests of `plugins/unreal_vfx/editor`: the names the Niagara translator writes and the VM bytecode
  decompilation over bytecode written in the test (`niagara_vm_test.odin`: the parameter map, the
  constant table, the data interface calls, the rejection of what it cannot read, the program of a
  CPU emitter and that of one born from a data channel with a system `SpawnConditional`, which stay
  in `.mirai/tmp/vfx-vm-test` for `mirai shaders check <program> --project demo`), the Niagara
  translation (`niagara_test.odin`: `niagara_data_interfaces_are_named_as_their_hlsl_calls_them`)
  and a Cascade system of a level against what Unreal evaluates
  (`a_cascade_system_gives_its_effect_what_unreal_evaluates`,
  `a_cascade_particle_without_an_end_lives_on` and
  `a_cascade_sprite_is_square_unless_its_alignment_gives_it_a_height`, `unreal_cascade_test.odin`).
  The warning that names the plugin of a class without it:
  `a_translator_of_a_plugin_takes_the_actors_of_its_class_and_places_its_assets` of `editor/scene`.
- Tests of `plugins/unreal_fluids/editor`: a FluidNinja output material reads the fluid by UV.
- The translators run in full in an editor session: import a corpus map with the bridge plugins it
  uses, and check the per-class actor report.
