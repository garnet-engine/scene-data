# Garnet Scene Data

A code-first loader for editable scene documents. Register component schemas
against concrete Crystal types, then give each schema a constructor that takes
validated properties. Register named entity factories for code-owned defaults
and behavior. The loader needs `garnet-ecs`, `garnet-content`, `garnet-math`
and `garnet-color`, none of which has native dependencies.

Crystal code owns behavior. A document only configures code-defined types and
invokes code-registered factories; there is no scripting language. The editor
edits documents through serializable `Operation`s; games never take edits
from outside.

```json
{
  "version": 1,
  "root": {
    "id": "player",
    "factory": "actor",
    "components": [
      {"type": "position", "version": 1, "values": {"x": 32}}
    ],
    "children": []
  }
}
```

Each node can have a factory, versioned component values, and ordered children.
Schemas expose field kinds, required keys and numeric bounds. Entity references
use document IDs, with forward references resolved before constructors run.
Asset IDs are resolved by the registered game code. Version migrations can
rewrite a component's field map before validation. A document carries neither
Crystal code nor runtime entity handles.

Build with `registry.build(json)`. The result is an ordinary builder tree that
can be adopted into a World. Access explicit nodes by source ID on that result.
Construction validates the document before running entity factories and
component constructors. Migrations run during validation and should be pure.
Graphical editing and reload policies can use the same schema metadata.

Projects using `garnet-scene` can require `garnet-scene-data/transform3d` and call `Garnet::SceneData::Transform3D.register(registry)`. This registers the same position, rotation (degrees) and scale properties used by the editor, and constructs native scene Transform3D components at runtime.

## Streaming a map

Use `SceneData::CellStreamer` for grids of JSON scenes, compiled scenes or
generated content. The optional `parent:` places the cells beneath a single
scene root so its camera, lighting and visibility apply to every adopted
subtree. Pass world X, zero and world Z for a horizontal map.

```crystal
cells = Garnet::SceneData::CellStreamer.new(registry, parent: level,
  cell_size: 64_f32, load_radius: 2, unload_radius: 3, max_entities_per_frame: 12)
cells.register_grid(Garnet::SceneData::CellCoord.new(-500, 0, -500),
                    Garnet::SceneData::CellCoord.new(500, 0, 500)) do |coord|
  registry.build(JSON.parse(File.read("map/#{coord.x}_#{coord.z}.json")))
end
cells.register_cell(Garnet::SceneData::CellCoord.new(4, 0, -1)) do
  registry.build(JSON.parse(File.read("east-pier.json")))
end
cells.update(world, player.x, 0_f32, player.z)
```

Call `update` once per frame at a world boundary. A block returns a fresh,
detached `Instance` on each visit and may run on a worker even after the
player leaves. Keep World reads and writes out of it. Only cells in range
start a load. Nearer ready cells mount first. The budget counts a root and
its direct children, each with its entire subtree. Leaving the outer radius
discards unfinished work and destroys any partial subtree. Call
`unload_all(world)` to release a map before removing its scene.

`register_grid` sets one inclusive range per streamer. Only its intersection
with the load radius is enumerated. Individual registrations override the
grid, as with the pier above. `set_radii(load, unload)` changes the view
distance on the next update, retaining in-range instances even if the player
has stopped moving.

## Annotated components


Annotate a component and include `Garnet::SceneData::Authored`. The schema,
decoder, encoder and live-edit binding are generated from the annotated
instance variables, so a component needs no hand-written `Schema` or
read/write lambdas.

```crystal
@[Data::Component(id: "example.gate", version: 2)]
struct Gate < Garnet::Component
  include Data::Authored

  @[Data::Property(min: 24, max: 144, default: 64)]
  getter width : Float64

  def initialize(@width)
  end
end

registry.register_all(GateProject) # every annotated type in the module, collected at compile time
registry.register(Gate)            # or one type
registry.register(Gate, Lever, Bridge) # or several, in order (not `{A, B}.each { |t| register(t) }`, which merges the types)
```

`Property` takes `key:` (defaults to the variable name; pin it before
renaming the variable), `min:`, `max:`, `default:` (defaults to the variable
initializer), `asset:` (a typed asset reference on a `String`), `slot:` (an
action link on an `ActionLink(E)`) and `label:`.

`Property` also takes inspector metadata:
- `doc:` is shown as the label's tooltip.
- `group:` puts fields under a collapsible header.
- `visible_if: {"motion", "ping_pong"}` shows the field only while that
  sibling holds that value.
- `step:` quantises sliders.
- `read_only: true` shows the value without a control.
- `units:` is shown after the value, such as `"m/s"`.

The same metadata reaches `Field` (and `Field#describe` for hand-written
schemas), the field descriptions tools read, and the JSON Schema
(`description` and `readOnly`). The inspector edits arrays and records with
nested controls: add, remove and reorder items, and edit record fields.
Each change is one undoable edit. Forms that collect values before
submitting (Add Component, batch edits and action arguments) still take
arrays and records as JSON.

Variables without `Property`
stay runtime-owned: decoding calls `new` with one named argument per authored
field, so constructor validation still runs, and a live edit replaces only
the authored fields with `copy_with`. `@[Data::Component(..., live: false)]`
opts out of live edits.

Types that are not components can include `Authored` too. Annotated with
`Component`, they are configuration records for another component:
`registry.register(MeshSetup, S::MeshDrawable3D) { |setup| ... }`. Without
the annotation they are nested `Record` fields. `registry.action(slot, Args)`
registers an action whose arguments are an `Authored` type. `Type.scene_binding`
(or `Data.binding(Type)`) returns the generated `Binding`.

Crystal annotations are inert, and a shard cannot add an inheritance hook to
`Garnet::Component`, so the one-line `include` is what expands the generated
methods inside the type. That keeps relative constants in annotation
arguments and variable initializers resolvable.

### Field kinds

| Crystal type | Field kind | JSON |
|---|---|---|
| `Bool` | `Boolean` | `true` |
| `Int32`, `Float64`, ... | `Number` | `1.5` |
| `String` | `Text` (or `Asset` with `asset:`) | `"text"` |
| `Garnet::Math::Vec2` / `Vec3` | `Vector2` / `Vector3` | `[x, y]` / `[x, y, z]` |
| `Garnet::Color` | `Color` | `[r, g, b, a]` |
| `Garnet::Math::Quaternion` | `Quaternion` | `[x, y, z, w]` |
| an `Enum` | `Enum` | `"snake_case_name"` |
| `Array(T)` | `Array` | `[...]` |
| an `Authored` struct | `Record` | `{...}` |
| `EntityReference(C)` | `Entity` | `"node-id"` |
| `T?` | optional `T` | `null` allowed |

Hand-written schemas use `Field.vector2`, `Field.vector3`, `Field.color`,
`Field.quaternion`, `Field.choice`, `Field.array` and `Field.record`.
`Properties` reads them with `vector3`, `color`, `choice`, `array`, `record`
and `decode(key, Type)`. Validation recurses into arrays and records,
including entity and asset references. Support another Crystal type by
adding `Codec.kind`, `Codec.decode` and `Codec.encode` overloads.
`Schema#to_json` describes fields for tools.

## Typed bindings and live edits

`Binding(T)` couples a `Schema` with a decoder and encoder for a Crystal
configuration value. Register it with `registry.register(binding, Component)`
and a block that constructs the component. Crystal can add or replace the
same configuration through `Draft#add_component` and
`Draft#set_configuration`. Define stable schema IDs and keys, field defaults
and constraints, and migrations in the project's shared registration code.

Use `Document#edit_live` outside an active World query or update boundary.
It validates the candidate, prepares changed component values, and commits
them to the existing preview. An inspector can pass `expected_revision`
to reject a stale edit. `undo` and `redo` replay authored configurations
through the same path. Keep simulation state in a separate component or
pass an `update:` proc that builds a replacement from the old component
and new configuration. Preparation callbacks must avoid mutating live
state. Use `live: false` for components that require recreation and
`Document#edit` for edits to the hierarchy or component set.

Register reusable scene documents with `registry.scene_asset(id, source)`.
`registry.instantiate(id, node: "west", overrides: [...])` builds a
registered scene asset, or a node from a registered factory, without writing
a document by hand. `Override.new(node, binding, value)` encodes a typed
override; `registry.instance_document` returns the equivalent document.
`draft.instantiate(parent, node, asset)` writes a reference to that scene.
Its descendants have qualified IDs such as `west/gate` in the live instance.
Entity references inside the source scene are local to each instance.
`set_override` and `reset_override` edit sparse, versioned field overrides.
Register `migrate_override` for sparse migrations, which can receive a subset
of the source component fields.

### Instance overrides, nesting and variants

A placed instance changes its source scene's structure too, and the edits are
stored on the instance node, never in the source:

```json
{"id": "west", "instance": "props.gate",
 "overrides": [{"node": "frame", "component": "props.size", "version": 1, "values": {"width": 5}}],
 "removed_nodes": ["lamp"],
 "added_nodes": {"frame": [{"id": "bolt", "components": [...]}]},
 "removed_components": [{"node": "door", "component": "props.glow"}],
 "added_components": [{"node": "frame", "type": "props.glow", "version": 1, "values": {}}]}
```

Source nodes are named by their IDs local to the source scene. A source scene
can place other scenes, and their nodes are named by qualified local IDs such
as `door/hinge`, so a placement can override nested instances at any depth.
The ordinary operations write these keys when they target a node of a placed
scene: `set` and `unset` write field overrides, `add_component`,
`remove_component`, `add_node`, `insert_node`, `instantiate` and `remove_node`
write structural ones. A node the instance added (`document.added?`) is
edited like any authored node. `Operation.revert(node, component, key)` drops
overrides again: one field, one component's, everything about a node
(restoring it if removed), a node the instance added (removing it), or, on
the placement itself, all of them. `document.modified?`,
`component_added?`, `removed_components` and `removed_nodes` report what an
instance changes.

A **variant** is a scene asset whose root places another scene asset, so it
stores only its differences, like any instance:
`{"version": 1, "root": {"id": "wide_gate", "instance": "props.gate", ...}}`.
Placing a variant gives its base's nodes their base IDs (`east/frame`); in
the variant's own document they are qualified by its root (`wide_gate/frame`,
see `registry.source_node_id`).

**Apply to source** turns overrides into ordinary operations on the source
scene's document: `document.source_edits(node, component, key)` returns the
source asset and those operations, and `document.apply_to_source(source_document,
node, component, key)` applies them there and reverts them here, so the
instance inherits the new source values. Applying a variant placement's
overrides goes into the variant, and applying the variant's into its base.
`registry.replace_scene_asset(id, source)` publishes an edited source scene;
documents that place it report `assets_stale?` and re-expand with
`refresh_assets`.

`Field.entity(key, Component)` filters entity references by registered
component type. `Field.asset(key, kind)` checks logical IDs registered with
`registry.asset` and leaves asset acquisition to the project. `Field.action`
checks the declared event slot and argument schema. `registry.action`
registers a compiled callback and `registry.action_link` constructs the
serializable link from typed arguments in Crystal. For UI click and hover
events, require `garnet-scene-data/ui_actions`, declare `garnet-ui` in the
project, register `UIActions`, and call `UIActions.connect(entity)` once in
the widget factory. The UI router's subscriptions read the current binding
on each dispatch, including after undo or a rebind.

### Standard 2D components

`SceneData::Standard2D.register(registry)` (also done by `SchemaPlugin` and
the editor host) adds `garnet.transform2d` (x, y, angle in degrees, scale),
`garnet.sprite2d` (an optional texture asset, size, anchor, tint and flips;
a white rectangle without a texture) and `garnet.camera2d` (zoom, rotation,
clear color, priority and an optional fitted world rectangle). They build
`Scene::Components::Transform`, `Graphics::Components::Sprite` and
`Scene::Components::Camera2D`, edit live, and read a running transform
back. 2D scenes use logical units with y growing downwards.

### Turning nodes off

A node with `"active": false` is built with `Garnet::Disabled`, so it and its
subtree are skipped by queries and not drawn (see `garnet-ecs`). The
`set_active` operation (`Operation.set_active(node, active)` or
`draft.set_active`) turns a node on or off as an undoable edit, applied to
live instances in place. In the editor, the inspector header's
Active/Inactive toggle and the `scene.toggle_active` command
(<kbd>Shift</kbd>+<kbd>A</kbd>) do the same, and inactive subtrees are
greyed in the hierarchy.

## Edit operations and undo

Every document edit is a list of `Operation`s, plain data that serializes to
one JSON object each. A local inspector, an IPC client and tests submit the
same edits:

```json
{"op": "set", "node": "west/gate", "component": "example.gate", "key": "width", "value": 96, "revision": 4}
```

`document.apply(operations)` applies them as one transaction and returns
their inverses. `Draft` methods inside `edit`, `edit_live` and
`edit_component` record the same operations. The available ops are `set`,
`unset`, `set_override`, `reset_override`, `add_component`, `set_component`,
`remove_component`, `add_node`, `instantiate`, `insert_node`, `remove_node`,
`move_node`, `reparent`, `reorder`, `duplicate`, `rename`, `set_active`,
`restore_node`, `replace_document` and `revert`. `set` and `unset` on a node inside a placed scene
write sparse overrides. An operation's `revision`, when set, must match the
document. `replace_document` swaps in a whole version 1 document (its inverse
restores the previous one); `document.replace(json)` applies it as one
undoable edit, which is how an editor restores a recovery draft or pushes
its document to a running game.

Undo and redo store inverse operations, not document snapshots. Node-local
edits invert to a `restore_node` of that node's previous data; structural
edits invert to the matching insert, remove or move. The document keeps the
parsed tree and caches its resolved nodes, so queries such as `nodes`,
`property?` and `override_origin` do not reparse JSON. If validation fails,
the tree, preview and history are rolled back.

`document.begin_gesture` groups live edits, such as the steps of a drag,
into one undo entry. Each `gesture.edit { |draft| ... }` publishes at once,
so the preview follows the pointer. `commit` records them all as a single
undoable edit and `cancel` reverts them, leaving the history as it was.
Other edits, undo and redo raise while a gesture is open.

### Structural live edits

For a preview attached to a World, published edits are diffed against the
preview's shape and applied to the live entities at the World boundary.
Added nodes and components are built and adopted, removed ones are
destroyed, moved nodes are reparented and sibling order is restored.
Unchanged entities keep their handles and runtime components. A node whose
factory or non-live component changed is rebuilt in place, and its kept
children move to the new entity. Entity references to a rebuilt node are
re-resolved. A detached preview, an edit outside a World boundary, or a
replaced root publish a rebuilt `#preview` instead.

### Scene node links and runtime state

Every entity a registry builds carries a `SceneNode` component with its
document node ID and its `Instance#serial`. `instance.node_id?(entity)` maps
a live selection to the document, and `instance[id]` maps back.

Runtime state is opt-in and separate from authored data. Annotate a runtime
component with `@[Data::State(id:, version:)]` (and include `Authored`) or
call `registry.state(binding, Type)`. `registry.snapshot(world)` or
`registry.snapshot(instance)` captures those components keyed by node ID.
After a rebuilt game relaunches and builds the scene from its document,
`registry.restore(instance, snapshot)` writes them back and returns the
locations it skipped. `migrate_state` upgrades older snapshots.
`SceneActivation#request_scene(..., snapshot:)` restores state before
adopting a scene.

## Material assets

Shared 3D materials are assets of kind `material`: a data document (see
[data assets](#data-assets-and-tables)) of a material schema, edited like
any data asset through **Materials & Shaders**, `get_data` or
`apply_document_operations`.

- `garnet.material_asset` is the standard material: tint, texture, the UV
  set the texture samples (`uv_set`, 0-3: 0 for the primary UVs, 1-3 for
  `TEXCOORD_1`-`TEXCOORD_3`; a mesh without the set uses 0), alpha
  (`opaque`, `cutout`, `blend`, `additive`), cutoff, unlit, double sided and
  casts shadows. The lighting controls include metallic, roughness, emission
  color and strength, normal scale and occlusion strength. Bind normal,
  packed ORM, occlusion and emissive maps independently and choose their
  UV sets. The inspector steps `uv_set` through whole sets.
- `garnet.material_asset.<program>` adds a fragment program's reflected
  Slang parameters (see `ShaderMaterials`). The built-in programs are
  registered by `Standard3D`; register your own with
  `MaterialAssets.register_program`.

```json
{"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
 "value": {"base": "props.wood", "tint": [0.2, 0.1, 0.05, 1]}}
```

A material whose `base` names another is an **instance**: it stores only
what it overrides and inherits the rest, so editing the base changes every
instance. Cycles and bases of another schema are errors.

The `garnet.material3d` component (`Scene::Components::MaterialRef3D`)
draws a node's meshes with materials: `material` for every draw, `slots`
for one per draw in order. A material without a texture keeps each mesh's
own texture, and one without a program keeps the mesh's program, so one
material can be shared by differently textured models.
`MaterialAssets.publish` resolves every material into a world's
`Scene::MaterialLibrary3D`. `SceneManager` does that for the project's
material assets at startup, and the editor does it whenever one changes,
unsaved edits included, so the scene view and Preview update on the next
frame. `MaterialImporter` tracks `.material` files and gives each a
thumbnail of the material on a sphere.

In the editor, **Extract Materials** on a node with loaded meshes (also the
`extract_materials` MCP tool) writes one material asset per distinct mesh
material and, once they are imported, gives the node a `garnet.material3d`
whose slots use them.

### Materials & Shaders in Workshop

Open a material from Assets or search by name or path in **Materials &
Shaders**. Drag the large preview to orbit. **Selection** uses the first
mesh of the selected scene node. Switch shapes to return to a primitive.
**Apply to selection** assigns the material to all draws of a node. Dropping
a material onto the scene or hierarchy does the same. Undo restores any
previous per-draw assignments.

Drag the dividers between **Library**, **Workbench**, **Preview** and
**Inspector** to resize them. Drag a tab to another panel's edge to dock
it alongside, or onto its tab bar to share the space. On smaller screens,
**Stack Material Panels as Tabs** gives the active panel the whole area.
**Restore Previous Materials Layout** switches back after stacking or
resetting. **Reset Materials Layout** restores the default arrangement.
Workshop saves the panel layout per project. Changing it leaves the open
graph and document undo history intact.

In a small **Preview** panel, the mesh shape, lighting and debug view
controls become three dropdowns. Expand the panel to see the full button
rows again. In a material function, **Preview** shows a software sample
of the selected node, or the first output if no node is selected.

Use **Create Instance** to make a variant. **Preview base** shows the
immediate parent, including unsaved edits, with the same camera and lighting.
The inspector still edits the instance. **Show instance** returns to its
preview. **Overrides only** shows the properties authored on the instance
alongside the values they would inherit. The count excludes the base link.

**Side by side** places the live base on the left and the instance on the
right. Drag either mesh to orbit both. They share the mesh, zoom, lighting
and playback time. Canvas materials use the same test image or selected
sprite on both sides. During comparison, the inspector edits the instance
and GPU timing measures only its stage. **Single view** closes the comparison.

The command palette and MCP expose `materials.stack_panels`,
`materials.previous_layout`, `materials.reset_layout`,
`materials.show_library`, `materials.show_workbench`,
`materials.show_preview`, `materials.show_inspector` and
`materials.compare_side_by_side`. The `comparison` field of
`get_mode_context` is `current`, `base` or `side_by_side`.

Use **Reset** on a property to inherit it again. **Reset overrides** clears
all local property edits and keeps the parent. **Make independent** removes
the parent link and copies the values authored along the chain, leaving
shader defaults free to change. Each action takes one undo step. The base
picker excludes incompatible shaders, broken chains and descendants.

**Batch edit…** opens a preview for the current material and its descendants.
Choose a numeric property and **Set**, **Multiply** or **Add**. Enter the
amount and press Enter to review the results. Values respect the property's
bounds. Toggle individual material names to exclude them from direct edits.
Children still inherit a changed parent unless they have an override. The
preview marks inherited changes and counts only writes. **Apply** groups
those writes into one undo step. If the base was excluded, the editor opens
the first changed child so Undo still works. Use **Save All** to persist
the family together. Cancel leaves every material untouched.

A **Graph** (`.matgraph.json`) describes a shader. Connect typed ports,
select a node to change its inputs, and expose inputs that should be
editable on instances. **Collapse Fn** extracts selected nodes into a
reusable function (`.matfn.json`). Wires from one source share a port.
Exposed inputs get independent ports so disconnecting a wire restores
each parameter's own value. Existing instances keep their bindings, ranges,
labels and overrides. Exposed constants stay in the caller and feed the
new function. If an exposed input has a wire, leave its source outside
the selection or disconnect it first. Include intermediate nodes when
a path leaves the selection and comes back, or extraction would create
a cycle.

Save edits before creating or extracting assets so the project can
refresh its database. The compiler expands
nested calls and reports missing functions and recursion. **Slang** opens
a fragment source file in the code editor. Automatic discovery uses
`.material.slang`. Plain `.slang` files need an explicit `shader` sidecar
so compute kernels and includes stay out of the material library.
Use the mesh shader interface
in `garnet.lighting` and binding 9 for the parameter block.

#### Editing Slang source

Open a shader in Materials for syntax highlighting, local completions and
compiler diagnostics. **Show Generated Slang** uses the same highlighting.
With `slangd` ready, hover for types and signatures or use **F12** or
Cmd/Ctrl-click to jump to a definition. A local definition selects the
declaration in the draft. An imported project or engine shader opens in
Code and the Materials draft remains unsaved. Both live diagnostics and
build errors refer to the active source revision.

The editor starts the engine SDK's pinned `slangd` on demand and otherwise
looks on PATH. Set `GARNET_SLANGD` to a specific executable or `0` to use
only local completions. **Restart Slang Language Server** retries startup.
Leaving Materials or closing the shader stops its server. The palette and
MCP expose `materials.go_to_definition` and `materials.restart_slangd`.

#### Surface layers

In a surface graph, **+ Add layer** inserts a Material Layer Blend ahead of
the output. The original surface supplies A. Set or wire the overlay on B.
A new layer's mask starts at zero, so it leaves the existing look intact.
A mask of one reveals B. In between, **Height influence** biases the blend
toward whichever side has more height. Zero influence gives an ordinary
mask blend. The blend uses the same weight for base color, roughness,
metallic, emission, occlusion, opacity, height and the normalized tangent
normal. World position offset stays on the surface output.

The inspector lists layers from top to bottom. Select a name to edit its
node. Expose its mask or other inputs to override them independently on
instances. **Up** and **Down** move the overlay with its mask, connections
and exposed bindings. **Remove** reconnects the remaining layers. Each
operation can be undone. If you split a bundle of surface connections or
share a blend output with another branch, the stack stops there to protect
your custom wiring. Edit that part in the graph.

To vary the stack across materials, turn on **Instance editing** in the
surface graph, save it and rebuild its bake. Open a material based on the
graph. **Visible** and **Hidden** toggle a layer without changing its mask.
**Up** and **Down** override the whole order in one undo step. Child
materials inherit both settings. **Reset order** restores the parent's
order (or the graph order on a root material). **Reset visibility** restores
one layer. Both leave the other overrides alone.

Instance editing supports up to eight connected layers. It adds two
scalars per layer and sorts overlays in the fragment shader without
adding shader variants. Hidden layers can still sample their inputs.
Leave it off for fixed stacks. Turning it off or disconnecting a layer
keeps its overrides in the material file, inactive until that layer ID
returns. Give a replacement layer a new ID to start with fresh defaults.

To let artists swap a layer, enable **Instance editing**, select its name
and choose an **Instance source**. Each choice reserves space in the shader
even when the instance still uses the graph.

| Source | Standard material inputs | Texture slots |
| --- | --- | ---: |
| Graph | Keep the graph's B inputs fixed | 0 |
| Values | Tint with alpha, metallic, roughness and emission | 0 |
| Color | Values plus the base color map | 1 |
| PBR | Color plus normal and metallic-roughness maps | 3 |
| Full | PBR plus separate occlusion and emissive maps | 5 |

Save and rebuild the graph. In the instance, choose or drop a standard
material under the layer. The picker filters out materials whose maps
would exceed the selected layout, including maps inherited from a parent.
All layers and the rest of the graph share the mesh sampler budget.
The material supplies surface values. The graph still controls the mask,
height blend and render state. The GPU uses each map's UV set. The
software swatch samples all maps on the same UV plane.

The instance stores a reference, so editing the source changes every
layer that uses it. **Use graph** overrides a parent's material with the
original B inputs. **Reset** removes that override and follows the parent
again. A layer can use a standard material or a child of one. Arbitrary
graph and shader programs cannot be used as layer sources.

For automation, use `set_domain` with `instance_layers` set to true on the
graph. With a material open, `get_mode_context` lists `instance_layers`
top first, including the keys and origins of each value. Use those keys
in `apply_document_operations` on the material. Higher numbers appear
above lower numbers. Equal ranks follow graph order. The prefixes
`mgLayerOrder_`, `mgLayerEnabled_`, `mgLayerAsset_` and `mgLayerData_` are reserved.
Use `set_input` on the layer's `layer_source` port with `graph`, `values`,
`color`, `pbr` or `full`. For a replaceable layer, set its reported `asset_key`
to a material ID or to JSON null for **Use graph**. Unset it to inherit.

The graph operations are `add_layer` with a unique `id` and optional `title`,
`move_layer` with `id` and `direction` (`up` or `down`), and `remove_layer` with
`id`. Layering uses the same texture slots as other mesh graphs.

#### Build settings and diagnostics

Select a **Static Switch** and choose **Off** or **On** to bake its False or
True input. A **Quality Branch** offers **Low** and **High** inputs. Connect
either input or enter its four channel values directly. In the graph inspector,
**Shader quality** controls how these branches are baked.

| Bake | What ships |
| --- | --- |
| Fixed | One program using each branch's saved choice. Existing graphs use this mode. |
| Low or High | One program using that tier across the graph and its functions. |
| Both | Two programs sharing the same instance settings. Identical programs collapse to one. |

With **Both**, use **Preview** to compare the two shaders and **Mobile default**
to choose the default for iOS and Android. The inspector estimates arithmetic
work and texture samples for each tier. Measure actual GPU time on the
target hardware. Changing the preview alone leaves the bake current.
Bake again after editing either tier or changing the mobile default on a
two-program bake.

The compiler checks both sides for graph errors. Work used only by the
inactive side drops out of the shader, sample estimates and inline texture
bindings. Shared nodes and exposed instance parameters remain available.
**Graph Settings** shows the number of possible static switch combinations
and the **Budget**. Two distinct tiers double this count once, regardless
of how many Quality Branch nodes they control. Enter a positive limit and
press Enter. An over-budget graph needs fewer switches or a higher limit
before it can build.

The editor analyzes edits immediately. When the engine's shader compiler
is installed, it builds after a short idle interval. **Compile** requests
a build immediately. To install the compiler, run
`scripts/garnet shaders build graphics/shaders` from the engine workspace.
Set `GARNET_HOME` to that workspace if the editor runs elsewhere.

- **Show Generated Slang** displays the source below the graph while keeping
  the library and inspector at full height. Select a diagnostic to locate
  its node or line. ALU and variant counts are estimates, not GPU timings.
  The MCP tool `compile_material` reports each backend separately. A null
  backend result means the target was never built. A successful build
  verifies code generation. Hardware testing is a separate step.
- **Compiled stats** opens a comparison of Vulkan, Metal / Direct3D 12
  and OpenGL / GLES after a successful build. Choose a mesh fragment,
  custom vertex or canvas fragment stage. Only stages built for this
  material appear. Each row counts static SPIR-V instructions, image
  operations, conditional branches, loops and functions before driver
  optimization. Metal and Direct3D share the same compiler input.
- Below the counts, select **macOS**, **iOS**, **D3D12**, **OpenGL**
  or **GLES** to inspect the installed stage's translated shader. Select
  the same button again to close it. Sizes are source bytes, except for
  Vulkan which reports the size of the SPIR-V binary. The MCP result
  includes these sizes in `target_bytes` per program and stage.
- The RGBA8 estimate assumes four bytes per graph sample, one lighting
  iteration and one fragment per pixel at 1920 × 1080 and 60 frames/s.
  Vertex fetches have a separate per-vertex estimate. A volume lookup
  costs two samples even when it uses one texture binding. This model
  excludes fixed renderer work, cache behavior, filtering taps, compression
  and overdraw. Use hardware counters to measure memory traffic.
- **Active branches** in the graph inspector lists the switch and quality
  decisions that reach the output. Click a local branch to frame its node.
  A switch nested in a pruned branch is omitted. MCP exposes the selected
  input ports under `stats.branches` and, for a distinct second tier,
  `alternate_stats.branches`. The variant budget still counts possible
  combinations, including switches inactive in the current preview.
- **Pin counts** snapshots all stages of the current revision and quality.
  Edit or switch quality to see signed differences beside each count.
  Only matching entries are compared. **Clear pin** or opening a different
  asset discards the snapshot. This comparison works without GPU timers.
  The MCP tool `compile_material` returns `compiled_stages` with a `spirv`
  map per entry keyed by `vulkan`, `metal` and `gl`. The list is empty
  until a successful build with a compiler supporting `--stats`.
- **Measure GPU** times the lit mesh in the Materials preview. Choose
  **Lit**, pause playback, exit node preview and wait for a successful
  shader build. The command skips four warm-up frames and collects 30
  distinct resolved frames. It reports the median and 95th percentile
  in milliseconds, plus median vertex and fragment times when the
  renderer supplies both. Stages can overlap. This measures the mesh
  pass at the displayed resolution, including its draw overhead. Use
  Profiler on a player build to measure the cost in the full scene.
- **Pin baseline** keeps a measurement while you edit the material or
  change the graph's preview quality. Measure again to see the percentage
  change in median time. A positive change means a slower pass. Keep the
  mesh, camera, lighting, preview time, renderer and resolution fixed.
  A different view suppresses the percentage. Opening another asset
  clears the baseline. Editing during a capture cancels it. A renderer
  without usable timestamps shows an unavailable message or times out
  after ten seconds.
- With Materials visible, use `run_command` with `materials.measure_gpu`
  to start or cancel a capture and `materials.pin_gpu` to pin or clear
  its baseline. The assistant can read `get_mode_context.material_preview`
  without enabling profiling. It shows the active program's scene inputs,
  capture progress, measured asset, revision, tier, sample count, resolution,
  timing values and baseline comparison. The preview timer covers the main
  mesh pass. Use `get_frame_dump` to inspect the shared `scene.color_capture`
  separately. Measurements stay local to the editor.
- Failed builds keep the last usable program on screen. To export a fresh
  render, open **Materials & Shaders**, return to the material output and
  wait for the shader to compile. Choose **Save Material Preview as PNG**
  in the command palette (`materials.save_preview`). The editor records the
  current camera, lighting, channel and playback time and renders a square
  1024 × 1024 image without editor controls. The console reports the new
  file in `.garnet/material-previews/`. In a side-by-side comparison the
  capture uses the instance. **Preview base** captures the parent.
- For the same render over MCP, call `render_material_preview` with
  `{"asset":"shader.glow","source":"viewport","size":512}`, replacing
  `shader.glow` with the open asset. Size defaults to 512 and ranges from
  16 to 1024. Omit shape, lighting and debug view overrides. Choose them
  in the editor first. The reply includes the original asset, document
  revision, preview time and view settings even if the selection changes
  during readback. A window and a ready preview are required. An unavailable
  renderer or a failed readback returns an error. This path supports
  compiled Slang, including custom shading and vertex displacement.
  Only one capture can run at a time across Materials and UI Builder.
- **Mesh textures** shows how many of the five material bindings the
  current shader uses. Click a texture to frame its node or the enclosing
  function call. Color samples keep the texture's color space. Normal
  and parallax samples use linear data. Any combination fits up to five.
  The canvas path still supports one auxiliary image.
- Each quality tier has its own budget. A texture parameter on an inactive
  branch stays editable and keeps its instance overrides without reserving
  a sampler. Changing the default still requires a new bake.
- To sample one image at several UVs, connect a **Texture Parameter** to
  multiple sample nodes. This uses one binding. Each sample still counts
  toward the estimated shader work. For separate masks, pack them into
  channels of one linear image and use the channel outputs.

### Packed texture sampling

Use one ordinary image of equal-sized cells, ordered left to right and
then top to bottom. Choose the image on the node or connect a shared
**Texture Parameter**. A shared parameter consumes one binding even if
several nodes use different indices, positions or directions. This works
in mesh and canvas programs, including on devices with one auxiliary
canvas image. Use the original atlas without sprite trimming or rotation.

- **Sample 2D Array Atlas** uses **Columns** × **Rows** and a zero-based
  **Slice**. The index rounds down and clamps to the available cells. UV
  defaults to the mesh or sprite UV. Wire an animated index for a flipbook.
- **Sample 3D Volume Atlas** interpolates through the same grid along W.
  UVW ranges from zero to one. W of zero selects the first slice, one
  selects the last, and intermediate depths blend adjacent slices.
- **Sample Cubemap Atlas** accepts a direction and uses the same 3 × 2
  layout as `CubeMapData#to_atlas_2d`. The top row is +X, −X, +Y and
  the bottom row is −Y, +Z, −Z. Connect a reflected view direction for
  an environment lookup.

Make the image dimensions exact multiples of the grid. The shader clamps
coordinates to the outer texel centers and samples mip zero so filtering
does not mix adjacent cells. These nodes use packed 2D images. They do
not allocate native array or volume resources or filter across cube seams.
The software thumbnail cache can downscale large atlases. Use the compiled
viewport to inspect fine detail.

### Navigating material graphs and functions

Graphs and functions open framed to the workbench. Resize the panel and
the overview follows it. Pan, zoom or jump to a node to keep that view
across resizes. **Frame all** resumes automatic framing. Very large graphs
keep a minimap when they reach the zoom limit.

**Find** searches the open canvas by title, node ID, type, function reference
or exposed parameter name, label, group and saved key. It also finds graph
group titles and notes.
**Prev** and **Next** cycle through the
matches. The palette searches for nodes to add. New nodes appear in an open
spot near the center of the view and become selected.

Select a node and use **Trace inputs** to see what feeds it, or **Trace uses**
to see everything it affects. **Frame all** returns to the whole graph.
**Arrange** places connected nodes in columns from inputs to outputs and
reserves space for thumbnails. Undo restores the previous layout in one step.
Moving nodes alone reuses the last successful shader build.

Choose **Open function** on a call node to inspect its graph. Select a named
input or output in the inspector to locate the corresponding node. **Back to
caller** restores the calling graph's selection, pan and zoom. Views are
remembered separately for each graph during the editing session.

### Editing a material function and its callers

A call node shows the referenced function's named inputs and outputs.
Select the call to see which values are **Inherited**. Enter a value and
press Enter to override that input for this call. **Reset** follows the
function's current default again. A connected input shows **From** and
the source socket. Click it to locate the source. Disconnecting restores
the previous override or inherited value.

Choose **Expose** beside an unconnected numeric, color or boolean argument
to make it editable on material instances. Its current value becomes the
instance default. Edit the name and label on the call, or choose **Unexpose**
under **Exposed Parameters** to keep the value local to that call. A wire
takes precedence while connected.

Choose **Open function** to edit the signature. Click **+ Input** or
**+ Output**, then choose Float, Vec2, Vec3, Vec4, Color or Bool. This adds
the port and selects its new canvas node in one undoable edit. Connect each
output to its source before using it. The caller shows the declared ports
and lets you preview each output separately. Deleting an interface node
keeps its slot on callers. Choose **Restore** beside the port to put the
node back on the canvas, then reconnect it.

Select an input to edit its name or default.
For a scalar enter a number, for a toggle use `true` or `false`, and for
a vector or color use an array such as `[1, 0.5, 0, 1]`. Output names are
editable too. Renaming keeps the port's position, so existing connections
and overrides still refer to the same slot. Return with **Back to caller**
to see the change. Save the function and rebake affected graphs for play.

Document operations use `set_input` with port `name` or `default` on the
function's interface node. On a call use `in_0`, `in_1`, etc. and set
`value` to `null` to reset. If a different function no longer declares a
previous input, the compiler reports it on the call. **Clear missing input**
removes the stale override, instance binding and incoming connection in one
undoable edit.

Standalone function thumbnails use the input defaults shown in the inspector.
At each call site, connected values take precedence over local overrides, then
the declared defaults. Missing or recursive calls contribute zero in software
previews. Check compiler diagnostics before baking.

Thumbnails and the software mesh preview evaluate the connected inputs
in dependency order, including paths through material functions. Long
chains retain their upstream values beyond 32 connections. Each thumbnail
reuses shared outputs within a pixel and evaluates uniform scalar math
once per image. Scrubbing time recomputes those values for the new frame.

### Previewing motion

Select **Play** beside the time slider to watch a graph that uses **Time**
or **UV Panner**. The preview starts paused at zero and loops every ten
seconds. Dragging the slider pauses playback at the chosen time. Use the
jump-to-start button to reset it. Switching tabs pauses playback.

The playhead drives the canvas, lit mesh, pinned output and animated node
thumbnails together. For example, pause on a wave crest, inspect the UV
panner's output, then choose **Final** to see that instant on the mesh.
Switching preview shapes keeps the time. A time input connected to the
panner takes precedence over the preview clock.

Playback never changes a saved asset or adds undo steps. Software previews
update at up to 15 frames per second during playback and resample when
paused. Compiled shaders read the playhead through `garnetTime()`. The
preview clock is independent of scene simulation and the running game.

### Inspecting one output

Select a node in a material graph and choose a socket under **Preview** in
the inspector. The main preview stays on that output as you select and edit
other nodes. Click the displayed node and socket name to jump back, or
choose **Final** to return to the complete material. Closing the graph or
removing the node also clears the preview.

The preview shows scalar values and Boolean masks in grayscale. For a
vector or color, choose a single component to inspect it in grayscale,
including alpha, or **All** to see the first three components as RGB.
For example, select **RGBA** on a texture sample and switch between
**R**, **G**, **B** and **A** to check packed maps. Use the sample node
for this, since the texture parameter itself only identifies an asset.

To repack a texture, connect its **RGBA** output to **Swizzle**. Each row
in the inspector names an output channel. Pick its source from the four
buttons, or enter a mask using RGBA or XYZW. For example, `bgra` swaps
red and blue while preserving alpha. A short mask repeats its last channel,
so `a` copies alpha to all four outputs. The inspector, thumbnail and
compiled shader share the same channel order. Invalid masks produce a
warning with the effective mask.

Thumbnails display RGB in sRGB and clamp only for display. A negative
direction can look black while still contributing to downstream operations
such as **Reflect**. To inspect it, connect the direction to a **Dot Product**
with an axis pointing in that direction.

On a sample or **Texture Parameter** node, click **Choose texture** to
browse project images in Assets. Selecting one returns to the graph.
**Clear** removes the local image. Undo restores it. If the texture input is
wired, edit the source node instead. A single Texture Parameter can supply
several samples, each with its own UVs.

With the shader tool installed, the editor compiles the chosen output and
its dependencies into a temporary unlit mesh preview. You can inspect a
disconnected branch even while another branch has an error. The final graph
still drives diagnostics, generated source, instances and **Bake for game**.
Previewing adds no edits to undo.

Without the tool, the pinned preview uses the same flat software evaluator
as the graph thumbnails. It samples project textures with repeating UVs
and bilinear filtering. The editor caches up to 32 decoded previews with a
maximum edge of 256 pixels. Color maps respect the image color space.
Normal maps use linear data. Normal and triplanar nodes assume a flat XY
surface facing +Z unless the graph supplies projection inputs. Missing or
GPU-only images show a checkerboard or flat normal. Scene color is a
placeholder. The software mesh preview and MCP graph preview use the
graph's center sample as a representative material. Use the compiled
viewport to check the full surface on actual geometry.

### Mapping a mask to a palette

Connect noise, a gradient, or a texture channel to **Color Ramp → Factor**.
The horizontal strip runs from 0 to 1. Factors outside the first and last
stops hold the nearest end color. Connect **Color** to the material's color
input and **Alpha** separately to its opacity or alpha input. Choose a
transparent blend mode when the surface should show through.

Select a marker or use the arrows to step through stops. Drag the marker
or enter its position, then edit the linear R, G, B and A values. The
checkerboard shows transparency. **+ Stop** samples the current color
halfway across the widest gap. **Remove** keeps at least two stops.
**Reverse** mirrors the palette. A drag makes one undo entry on release.

- **Linear** blends evenly between adjacent stops.
- **Smooth** eases in and out at each stop.
- **Constant** holds a color until the next stop for crisp bands.

A ramp stores 2 to 16 stops in the graph or material function. The shader
bakes the palette without a texture lookup. To animate the mapping, drive
**Factor** from another node or expose it as an instance parameter.

### Building a repeatable pattern

Use **Value Noise** for smooth transitions between random values, **Perlin
Noise** for flowing detail, or **Voronoi Noise** for cells. The Voronoi
**Distance** output measures distance to the nearest point. **Cell** gives
a constant value inside each cell.

Choose **Free** for continuous noise across a surface. Choose **Tile** to
make opposite edges meet over one UV unit. Scale then rounds to a whole
number of cells, with a minimum of one. For example, set Scale to 5 and
connect a UV Panner to scroll the same seamless patch across a surface.

Change **Seed** to vary the pattern without moving the UVs. Seeds use
whole numbers. Expose Seed as a material parameter to vary instances.
Previously saved noise nodes open in **Legacy**, which keeps their original
sine-based shader pattern. Choose Free or Tile to switch to the seeded
pattern shared by the software preview and the shader.

For Value and Perlin, **Octaves** adds up to six layers, each with twice
the previous frequency. **Gain** controls how much each successive layer
contributes, from 0 to 1. More layers increase shader cost. Start with
one and add detail while viewing the material at its intended size.

### Local fog volumes

Use **Create Fog Volume Graph** in the command palette. Compile it, make a
material from the graph and add **Unit Box 3D** to an empty scene node.
Assign the material to the node. Move, rotate or scale it to place fog in a room, over a
marsh or along a shoreline. The preview automatically uses the box.

- **Density** controls extinction per world unit. At 0.693, roughly half
  of the light from behind the fog reaches the camera per unit of fog.
- **Albedo** scatters the scene ambient color. **Emission** supplies color
  in darkness. Both contribute in proportion to the fog density.
- To shape the fog, connect **Volume Coordinates** to **UVW** on a
  **Volume Sample**. Set the slice atlas, columns and rows, then wire
  its red channel to **Density**. Use **World Position** instead for a
  pattern that stays fixed when the box moves.

The shader samples between the box entrance and exit, clipped to the
camera near plane and opaque scene depth. Low quality uses 8 samples per
ray and High uses 24. Texture costs multiply by that count, so use the
smallest box that covers the effect. The software swatch approximates a
unit path at the center slice. Use the compiled preview for depth.
Volumes use transparent draw ordering. Intersecting transparent objects
and overlapping volumes have no per-sample depth sorting. This effect
does not cast volumetric shadows.

### Matching scene fog

Select the output node in a Surface, Terrain Layer, Decal or Unlit graph.
Set **Scene Fog** to 1 to use the distance fog, ground fog and directional
scattering from **Environment & Fog**. A constant 0 keeps the original
appearance and omits fog calculations. Values between 0 and 1 blend the
two results. Expose this input to adjust individual instances, or connect
a mask such as **Vertex Color → A** to vary it across a mesh.

Use **Fog** beside the mesh lighting controls to compare the compiled
material in clear air and mist. In a compact panel, open the lighting menu
and choose **Enable fog**. The preview scales both fog layers to the mesh
bounds. Orbit to see the denser ground layer. This changes only the GPU
preview. The command palette and MCP expose the same toggle through
`materials.preview_fog`, with its state in `material_preview.fog`.

Fog affects the shaded, tinted color before alpha blending. Additive
particles fade with distance without adding the fog color again. If a
graph samples an already fogged scene, mask out that contribution to
avoid applying the effect twice. Recompile and bake after editing the
output to use it in the player.

### Refraction and soft intersections

On mesh graphs, **Scene Color** reads the opaque scene behind the mesh.
Use it directly for a clear window, or connect **Screen UV** through a UV
offset to distort what you see. Screen coordinates start at the top left.
The lit preview adds a blue grid with an amber stripe to make displacement
visible as you orbit. Sprite and Post graphs still sample the input image.

One extra render of the opaque and cutout geometry is shared by all readers
in the view. It excludes translucent geometry and other readers. Look for
`scene.color_capture` in the profiler. Scene Color reserves one map slot,
leaving four texture slots, up to three of which can be sampled in the vertex
stage. Disconnecting it or choosing a quality branch that omits it skips
the capture.

For soft intersections, choose **Blend** or **Additive** and connect
**Depth Fade** to alpha. The distance controls how far from opaque geometry
the surface becomes fully visible. Depth alone needs no color capture.
Rebuild older bakes that use these nodes to include the scene inputs.

### Lighting terrain and decals

Terrain Layer and Decal graphs on meshes use the same direct lighting as
Surface. Metallic and Roughness shape the response to scene lights. A
connected or exposed Normal supplies a world-space direction for direct
lighting and diffuse probes. An untouched Normal follows the mesh. A
zero-length vector falls back to the mesh normal. Decal Opacity still
controls blending and cutout, and Emission stays visible in the dark.
Terrain AO affects indirect light. Rebuild old programs after upgrading.
Terrain now follows scene lighting without a fixed brightness boost.

**Create Soft Particle Graph** in the Materials command palette makes
an Unlit effect with an editable color, radius and fade distance. Compile
it, create an instance and use **Apply to selection** on a **Particle
Emitter 3D**. You can assign the material while emission is stopped.
The graph fades toward the edges and as each particle ages. Depth Fade
softens intersections with opaque surfaces. Choose Blend or Additive
when using depth fade. Bake the graph to use it in a player build.

Use **Particle Info** in a Surface or Unlit graph to drive vertex offsets
and shading together. Age runs from 0 to 1 and Remaining runs from 1 to 0.
Seed stays fixed for each particle. Intensity comes from the emitter.
Style is 0 for flame, 1 for spark, 2 for smoke and 3 for ember. Embers are
stationary at age 0.5. Emitter tint multiplies the instance tint. Shape
previews and ordinary meshes cycle through a one-second lifetime with
seed 0.5 and intensity 1. Particle Info and Terrain Splat require different
draw inputs and cannot share a graph.

For standalone `.vfx.json` effects, set an emitter's `material` to a 3D
material instance ID or `sprite_material` to a Sprite instance ID. Pass
the scene's MaterialLibrary3D to `to_draws_3d(materials: ...)` or
MaterialLibrary2D to `to_drawing(materials: ...)`. Missing libraries or
IDs fall back to the emitter's own settings at runtime. Material preflight
checks the references in project and packaged effects.

Rebake older Particle Info graphs for batched 3D effects. Style is 4 for
billboards, 5 for stretched billboards and 6 for ribbons. Intensity reads
`emissive_scale`. Use **Local UV** for the shape and UV0 to sample the
flipbook. This keeps the shape centered as frames advance. On ribbons,
Local UV runs along the strip. **Vertex Color** carries the lifetime color
and alpha. New Soft Particle graphs already use both inputs.

In the Materials command palette, **Create Terrain Blend Graph** creates
a Terrain Layer graph wired for sand, grass, earth and rock. Compile it,
create an instance, then use **Apply to selection** on a Terrain 3D node.
The four colors and roughness values are instance parameters. The same
graph can dress multiple tiles with different paint. You can assign it
before a terrain mesh finishes loading.

**Terrain Splat** reads the terrain's linear control texture in tile UVs.
Red, green and blue paint the first three layers. The remainder supplies
rock. Steep slopes transition to rock using the terrain's Cliff Slope.
Terrain without a painted map uses the generated splat or derives masks
from height and slope when no atlas is set. Wetness follows Water Level
and Tiled UV follows world XZ and Tile Scale. Standalone shape and node
previews show one layer per corner. The graph reserves one of the five
mesh samplers for terrain data. It can also run in Surface and Unlit
graphs.

**Terrain Blend** normalizes the weights, mixes the four color inputs
and blends the four Layer values in the same order. Connect textures or
procedural colors to the layer inputs, or use Value for roughness or
height. For height displacement, keep the value inputs vertex-compatible.
Color inputs can still use fragment-only operations. Shader displacement
changes the render mesh only. Gameplay height queries use the heightfield.

To paint a surface with a volume, select a **Projected Decal** in Scenes
and use **Apply to selection** on a standard PBR material or a compiled
Decal instance. You can also drop the material onto its hierarchy row.
Undo restores the previous assignment. Rebuild older Decal graphs before
assigning them to a projector. A mesh-only shader cannot be assigned to
the projector through these controls.

The graph runs on the receiving surface inside the box. UVs span the box
from left to right and top to bottom. World position and normal come from
opaque scene depth. The component controls the projection volume, angle,
border and depth fades, and multiplies graph opacity. Projection always
uses alpha blending without depth writes. The same asset on a mesh or a
preview shape keeps its normal mesh UVs and blend mode. The per-draw
projector block is private and included in the uniform byte budget.

### Moving mesh vertices

On a **Surface** or **Unlit** output, **World Offset** adds a
three-component vector in world units after morphing, skinning and the model
transform. Set a constant in the inspector, expose it for instances, or
connect a node. An unconnected zero offset uses the standard mesh vertex
program unless exposed or the graph also uses a Vertex Interpolator.

On **Terrain Layer**, **Height** moves each vertex along its original world
normal. A height of 0.5 leaves the surface in place. A value of 1 raises
it by half a world unit and 0 lowers it by the same amount. Use a multiply
and add to remap larger ranges. Connect a painted height channel or the
Height output of a Material Layer Blend. Its pixel normal map can remain
connected to the same blend. Use enough mesh subdivisions for the relief
you need. Displacement changes the rendered mesh, leaving physics and
navigation geometry unchanged.

For a bobbing mesh, connect **Time → Sin Time** to **Make Vec3 → Y**, then
connect that vector to **World Offset**. Use **Multiply** to scale
the height. Select the lit mesh preview and start playback. For a bend,
scale the movement by a vertex color channel painted along the mesh.
Vertex calculations see the original world position. Fragment calculations
see the displaced position. A node used in both stages runs once per stage.

Use vertex attributes, procedural noise, math and material parameters.
**Sample Texture** can read up to four assigned or exposed data textures
in the vertex stage. These use linear values at mip level zero. A sample
shared with the fragment stage keeps the same data binding and uses
automatic mip selection in the fragment. Screen data, facing, normal maps,
triplanar samples, tangent-frame operations and custom Slang nodes require
the fragment stage. A diagnostic identifies an
unsupported connection. **Show Generated Slang** includes both entry points.

Offsets move the silhouette in the lit view, debug views, shadow maps,
camera depth, outline masks, normal/roughness and velocity passes. Motion
vectors project each sample with its own camera matrix. When **Time** or
a **Panner** using the built-in clock drives the offset, the velocity pass
also evaluates the offset at the previous scene time. For example, a
bobbing mesh produces motion vectors even while the camera stands still.
Static graphs and paused clocks skip the second evaluation.

TAA and motion blur provide the previous clock automatically. Reset the
renderer’s temporal history after a camera cut. When rendering velocity
directly, pass `frame.velocity_frame(previous_time: last_time)`. The first
frame defaults to the current time. Rebuild existing vertex graph bakes
to include the new calculation. The second evaluation reuses the current
mesh inputs and material parameters, so it cannot reconstruct changes
made by editing a parameter or replacing the mesh between frames.

Garnet keeps meshes with a custom vertex stage through frustum, BVH and
software occlusion tests because their original bounds can be misleading.
This can increase draw counts. Visibility ranges and LOD settings still
apply. For an occlusion proxy, use a shape that stays inside the mesh
throughout the animation.

Collision shapes and shading normals stay unchanged. Large bends can make
lighting look wrong. Check silhouettes in the compiled mesh preview.
Software thumbnails only evaluate colors. Bakes with a vertex stage use
material program version 2. The player continues to load version 1 materials.

### Receiving shadows and coating a surface

Select a Surface, Terrain Layer or Decal output and open **Shadows &
clear coat** in the inspector. Each input accepts a value, a connection or
an exposed parameter.

- **Receive Shadow** defaults to one. The first directional light uses the
  scene's shadow map, including cascades. Fill lights, ambient light and
  emission stay visible. Lower the value to soften the darkening, or use a
  constant zero to compile out this shadow lookup. **Casts shadows** controls
  whether the mesh blocks light for other objects.
- **Clear Coat** adds a dielectric highlight over the base surface and
  attenuates the underlying direct light by the reflected fraction. Try
  a wetness mask here to make only parts of a rough stone glossy. A constant
  zero (the default) skips this second reflection calculation.
- **Coat Roughness** controls the width of that highlight independently of
  the base roughness. It defaults to 0.2. **Coat Normal** accepts a world-space
  direction. Leave it at zero to follow the base shading normal, or connect
  a smoother normal for a polished layer over a textured base.

The coat responds to direct lights. It adds no environment reflection.
The inspector includes an estimate for the additional work per light.
Connecting **Diffuse Light** on a Surface replaces physical direct lighting.
The inspector hides the inactive controls and keeps their values and wiring
for **Use PBR**. Rebuild existing bakes to pick up directional shadows.

### Checking shadows in the material preview

Use the shadow menu beside **Fog** in the mesh preview. In a compact
panel, open the lighting menu instead. The following choices apply to
the compiled mesh and to both sides of a base and instance comparison.

- **Split light** blocks part of the key light with a card visible only to
  the shadow camera. Orbit the mesh to compare lit and shaded areas. Use
  this to check **Receive Shadow** or custom lighting. An unlit shader
  ignores shadows unless it reads the lighting nodes itself.
- **Ground shadow** places a neutral floor beneath the mesh. The mesh
  casts onto it using its current material and vertex stage. Turning off
  **Casts shadows** or using a translucent material leaves the floor lit.
- **Shadows off** removes the extra geometry and shadow pass. This is the
  default. Selecting Unlit lighting or a debug view also turns shadows off.

Enabling either test selects Lit and switches an Unlit rig to Studio.
The shadow map is 512 × 512 and follows the mesh bounds. The test does
not edit scene lights, move the mesh or change the material. Canvas and
software thumbnails do not render the shadow map.

The command palette and MCP expose `materials.preview_shadow_split`,
`materials.preview_shadow_ground` and `materials.preview_shadow_off`.
Read `material_preview.shadows` for the selected mode (`split`, `ground`
or `off`).

### Inspecting material channels

Choose a mesh in **Materials** and switch from **Lit** to a channel.
**Rough** and **Metal** show the final scalar values as grayscale. **AO**
shows indirect light visibility, with white for full visibility. **Emission**
shows light added by the material. **UVs** repeats the mesh coordinates in
red and green before texture transforms. **Albedo** includes instance tint.
**Norm** encodes normals as RGB. Switch back to **Lit** for lighting and fog.

Graph channels compile in the background using a temporary program. They
keep the graph's vertex stage, texture inputs, instance overrides and alpha
coverage. The same program shows both sides of a base/instance comparison.
Inspection leaves the project registry and game bake unchanged. Only channels
available in the current domain appear. Handwritten Slang has no declared
material channels, so its mesh preview offers Lit and Complexity.

**Complexity** uses the renderer's static fragment instruction heatmap.
Use **Measure** in Lit mode for GPU time. The command palette and MCP
`run_command` support `materials.preview_view_<name>` with `lit`, `albedo`,
`normals`, `roughness`, `metallic`, `uvs`, `occlusion`, `emission` or
`complexity`. Read the selection in `material_preview.debug_view` from
`get_mode_context`. By default, `render_material_preview` uses
`source=software` to preview assets without changing the active tab.
This approximation supports standard materials and graphs. It samples the graph across the mesh using the
selected output and opacity, including draft values inherited from parent
materials. Exposed controls keep their bindings after a rename. Instance
layer visibility and order affect the preview without editing the graph.
Cutout pixels reveal the background. Complexity uses an ALU estimate.

For standard materials, Lit combines the base texture and tint with
metallic, roughness, occlusion, emission and normal maps. Each map uses
its assigned UV set or falls back to the primary coordinates. Normal
maps use authored mesh tangents when present and UV gradients otherwise.
The channel views retain the base texture's cutouts. Software sampling
respects atlas regions, clamp, repeat, mirror and the magnification
filter. It uses a single image level up to 256 pixels per edge.

The software preview uses the same UV evaluator as graph thumbnails.
It approximates lighting and scene inputs, leaves the mesh undisplaced
and cannot execute custom Slang. For large images and deep graphs it
reuses samples within a UV grid of up to 256 × 256 cells. The silhouette
and depth buffer retain the requested image resolution. The editor lowers
software resolution during playback and restores it on pause. Use the
compiled mesh viewport to verify the final result.

### Custom lighting

Select **Surface Output** and choose **+ Toon lighting**. The editor adds
three connected nodes and selects **Step**. Adjust **Edge** to move the
boundary between light and shade. Replace Step with a **Color Ramp** for
multiple bands. All three nodes are editable, and one undo removes the
setup. Choose **Use PBR** on the output to disconnect the custom lighting
while keeping the nodes for later.

- **Scene Light** reads the current light when connected through **Sum
  Lights**. Elsewhere, including a preview of an intermediate socket,
  it reads the first light in the frame. With no lights its outputs are
  zero. **Direction** points toward the light in world space. **N · L**
  is the clamped dot product with the geometric normal. To use a normal
  map, connect its world-space normal and Direction to **Dot Product**.
- **Sum Lights** evaluates your **Response** for each active light and
  adds the results, multiplying by each light's radiance and shadow
  visibility. Radiance includes range falloff and spot cones. Connecting
  **Radiance** to Response directly would apply it twice. **Shadow** sets
  the shadow strength from zero to one for the first directional light.
  Multiple sums share a loop. Combine their outputs after summing.
- **Diffuse Light** on Surface Output multiplies the input by the base
  color in place of the physical direct lighting calculation. This bypasses
  the metallic and roughness response. Indirect lighting, ambient occlusion,
  emission and alpha still apply. For complete control use **Unlit Output**
  and mix in **Indirect Light** explicitly for lightmaps, probes or ambient.
- The inspector estimates the extra graph arithmetic and texture samples
  per additional light. The baseline includes one iteration. These counts
  exclude engine lighting and shadow filtering. The compiler moves shared
  work such as base texture reads outside the loop when it can.

Lighting nodes work in Surface and Unlit fragment graphs. Software node
thumbnails use a single white light. Inspect the compiled mesh under the
preview lighting presets to judge the material.

### Choosing arithmetic precision

Under **Graph Settings → Default precision**, choose **Full**, **Half**,
or **By tier**. By tier uses Half for Low and Full for High or Fixed.
Choose **Bake → Both** to produce both variants and switch **Preview**
between them. Identical variants still share a single program.

Select a calculation and change **Precision** to override the graph.
**Inherit** follows the calling graph, including inside reusable functions.
The control applies to scalar math, interpolation, vector arithmetic,
Overlay, Multiply and Screen blends, Desaturate and Contrast. The compiler
keeps uniform storage, texture sampling, transforms and stage interfaces
at their existing widths. Full on a downstream node cannot recover detail
that was rounded away earlier.

- Metal uses half operands. Direct3D requests minimum 16-bit precision.
  OpenGL, OpenGL ES and Vulkan retain full precision so the same bake
  works without optional 16-bit arithmetic support.
- Try Half for colors and masks. Keep world coordinates, long-running
  clocks, fine thresholds and small divisors at Full. On reduced targets
  the guard for division, modulo, logarithm and remapping uses the smallest
  normal half value (about 0.000061) to avoid flushing the guard to zero.
- Compare the compiled mesh or canvas on the intended hardware. Software
  thumbnails do not emulate rounding. A driver can optimize operations
  or use wider intermediates. The inspector counts graph nodes that
  request Half in the current tier. Measure frame time separately.

For document operations, use `set_domain` with `precision` set to `full`,
`half` or `tier`. On a supported node use `set_input` with port `precision`
and value `inherit`, `full` or `half`. The compiler reports the count in
`stats.half_nodes`.

### Choosing where a calculation runs

In a **Surface**, **Terrain Layer** or **Unlit** graph, insert **Vertex Interpolator** between
a calculation and its consumers. For example, connect **Value Noise** to
**Value**, then **Out** to **Roughness**. Select the interpolator to compare
two ways of evaluating the same graph.

- **Vertex** evaluates the input at the mesh vertices. The GPU blends the
  results across each triangle before the fragment shader uses them.
  This works well for broad gradients and slow changes on a dense mesh.
- **Pixel** evaluates the input in the fragment shader. Use this for fine
  detail, hard edges, or to see how much detail interpolation would remove.
  Switching to Pixel frees the slot and keeps all connections in place.

The inspector shows estimated arithmetic work by stage and lists the active
interpolators. Click a slot to frame the node or its enclosing function call.
Each shader has four slots, each carrying up to four components. Pack related
scalars with **Make Vec4** and retrieve them with **Split Vector**. An interpolator
can feed several consumers. A separate connection from its input directly
to a fragment calculation still evaluates that input in the fragment stage.

The same vertex input restrictions apply as for **World Offset**.
The interpolated result is available only to fragment calculations. On a
graph with both features, the vertex inputs see the mesh before displacement.
Quality branches allocate slots independently for each tier. The software
thumbnail shows the input value at each sample. Use the compiled mesh
preview to judge the effect of triangle size. Check frame time on the
intended hardware because a custom vertex stage can also affect culling.

### Working with mesh coordinates

Use **Object Position** for patterns that should stay attached to a moving
mesh. It reads the mesh coordinates before skinning and the model transform.
Use **World Position** to align a pattern across separate objects.

**Transform Direction** converts a direction between tangent and world
space. Choose the conversion under **Space** in the inspector. For example,
wire **View Direction** into **World → Tangent** to find the camera direction
relative to the texture axes. The shader uses vertex tangents and their
handedness when present. Otherwise it derives the axes from the base UVs
and surface position. If those UVs collapse, it builds perpendicular axes
from the normal.

**UV Parallax** shifts UVs along the surface using a single height value.
A height of 0.5 leaves the UVs unchanged. Depth controls the offset.
Leave **World View Dir** disconnected for the camera direction or supply a
world-space vector to preview a fixed angle. The offset does not trace
through a height field or simulate occlusion.

Use **Parallax Occlusion** for a height map with overlapping details such
as the edges of bricks. Choose a texture or wire a **Texture Parameter**
to **Height Map**. Select the packed height channel (R by default).
White is the surface, black is the bottom. The shader treats the selected
channel as linear data. Leave UV and World View Dir disconnected to use
the base UVs and camera direction.

Connect the **UV** output to the UV inputs of your albedo, normal and
other texture samples to keep them aligned. **Depth** sets the scale of
the shift in UV units. The shader limits the offset at grazing angles.
Inspect **Hit Depth** to see the first intersection, from 0 at the top
to 1 at the bottom. A missing map leaves UVs unchanged and returns zero.
This mesh effect changes texture coordinates only. Geometry, silhouettes,
shadow casters and the depth buffer stay unchanged.

Choose **Low** (8 layers), **Medium** (16) or **High** (32). Each trace
takes one initial sample and up to one per layer, stopping when it hits
the height field. The inspector estimates the maximum. Try a lower setting
or **UV Parallax** for distant or inexpensive materials.

New **Parallax POM** stock functions use this node. Connect UV coordinates
to the first input, a height texture to the second, and adjust depth on
the third. Previously saved functions keep their original scalar offset.

Software thumbnails use a flat XY patch facing +Z with the camera above
its center. Use the compiled mesh preview to see the effect of actual UV
orientation, tangent handedness and object transforms.

### Organizing a graph or function

Box-select nodes and choose **Group**. Drag the frame header to move the
members together. Individual nodes can still move independently. Select
the frame and choose **Fit** to enclose its members again. **Select nodes**
selects the members for tracing or editing. Shift-click a group header and
the nodes to add or remove, then choose **Add to group** or **Remove from
group** in the inspector. **Ungroup** removes only the
frame. **Arrange** fits frames to rearranged members in the same undo step.

Use **+ Note** to place a separate text annotation in open space. Select
a note or frame to edit its text in the inspector. Press Enter or choose
**Apply**. Pick a color to distinguish sections, and drag the lower-right
corner to resize. Notes support copy, paste and duplicate. Group membership
is explicit. Dragging a node across a frame boundary leaves membership alone.

The document operations are `group`, `update_group`, `ungroup`,
`add_comment`, `update_comment` and `remove_comment`. Rectangles use graph
coordinates in the order x, y, width, height. Annotations are optional in
both file types and don't affect the compiled program or require rebaking.

```json
[
  {"op":"group","id":"foam","title":"Foam mask","nodes":["noise","threshold"]},
  {"op":"add_comment","id":"tip","text":"Keep the edge soft","rect":[40,360,220,80]}
]
```

### Organizing exposed parameters

Select a parameter in **Exposed Parameters** to focus its node. Edit
**Name** for the graph, **Label** for instance inspectors and **Group**
to organize related controls. A blank group uses **General**. Click a
group heading in the graph or instance inspector to collapse or expand it.
Press Enter or choose **Apply** to commit the fields in one undo step.
A generated label follows the name. A custom label stays as authored.

For a scalar, enter **Min** and **Max** to give instances a slider. Clear
both fields to restore number entry. The minimum must be below the maximum
and the interval must include the default. When tightening a range, the
inspector checks existing material values, including open drafts. If an
override falls outside the new limits, adjust that instance or widen the
range before applying.

The saved key stays fixed so existing overrides, inherited values and shader
bindings keep working. Use that key in material JSON and code. The graph
stores it as `binding` only when the name differs. Undo and redo affect the
graph alone. Save and rebake to update packaged inspectors.

Document operations can change any subset of the fields in one edit.

```json
{"op":"set_parameter","name":"moss_scale","to":"patch_size","label":"Patch size","group":"Vegetation","range":[0.5,16]}
```

Use `"range":null` to remove the limits. The existing `rename_parameter`
operation still accepts `name`, `to` and an optional `label`.
The new name must be an identifier and cannot reuse
another parameter's name or saved key. Removing an exposure is a separate
operation and does not preserve the binding for a future exposure.

### Graph render settings

New instances inherit the graph's alpha mode, double-sided rendering and
shadow casting. Change a property on an instance to override it, or choose
**Reset** to inherit again. Older instances may have explicit values copied
from the graph when they were created. Those values stay in place until reset.

The mesh renderer uses the effective alpha mode for each draw. Opaque and
surviving cutout pixels are solid. Blend and additive outputs scale the RGB
contribution by opacity. Instance tint multiplies the graph color and alpha.
Graph outputs use straight color. Hand-written shaders must supply the
premultiplied output expected by the blend pipeline themselves.

### Previewing sprite and post-process graphs

After a successful native build, **Canvas** previews the 2D program. Use
**Test image** for a color and transparency ramp, or select a sprite in
Scenes and choose **Selected sprite** to use its texture region. Scrub
**Time** to sample animations from 0 to 10 seconds without changing the
graph. Choose a mesh shape to compare the 3D version. **Show Generated
Slang** follows the active preview.

A new sprite or post graph defaults to alpha blending. An unconnected
Color or Alpha port multiplies the input image by its value. Connect a
port to replace that channel. **Scene Color** and an unassigned texture
sample read the input image. One named texture can be sampled alongside
it. UVs are local to the input region. The canvas shader handles atlas
rotation, image row orientation, alpha conversion, tint and coverage.
Mesh inputs such as world position, world normals or depth, and graphs
using multiple named textures, produce a mesh-only bake with a warning.

To light a sprite, connect **Sample Normal Map** to **Normal**. Assign
a linear normal map in the sprite's local UV space. It uses the single
auxiliary texture slot. **Light Direction** points toward the light in
sprite coordinates, with positive Z facing the viewer. **Light Color**
scales the diffuse response. **Ambient** adds fill light and **Emission**
is added after lighting. A zero light direction leaves just fill and
emission. Expose these controls to animate them per instance. The light
is local to the material and independent of the scene-wide 2D lighting
pass. Plain sprites keep the original unlit path.

**Bake for game** stores both programs together. After loading the bake,
use the resolved instance schema and values with the drawing API. For
example, with `SD = Garnet::SceneData` and `G = Garnet::Graphics` as
Crystal aliases, a sprite draw and a post-process pass can be built as
follows.

```crystal
draw = SD::MaterialAssets.canvas_draw(registry, schema, values,
  G::Drawing::QUAD, region, transform: transform, time: seconds)
pass = SD::MaterialAssets.canvas_pass(registry, schema, values, time: seconds)
chain = G::EffectChain.new([pass] of G::ImageEffect)
```

Use the draw for a textured quad or apply the chain with
`canvas.effects(chain) { canvas.draw(content) }`. Pass time in seconds as
a Float32. Reuse the draw or pass while its inputs are unchanged. The draw
applies instance tint and blend mode. The chain uses its own compositing
and receives the shader parameters and alpha settings. Rebuild earlier
sprite and post bakes to get the canvas stage.

With `Standard2D.register`, choose a baked Sprite or Post-Process instance
in **Materials & Shaders**. **Apply to selection** shades the selected sprite
while preserving its atlas frame and multiplying its tint. You can also
drop the instance on an unlocked sprite in the 2D view or its hierarchy row.
**Apply to subtree** filters a node and all its children as one image, after
the node's built-in effects and before masking. Each action is independently
undoable. In the inspector, change or remove **Sprite Material**
(`garnet.material2d`) and **Post Process 2D** (`garnet.post_process2d`)
independently. Both use the `material` asset field.

For a procedural background, choose **Create Sky Graph** in the Materials
command palette. Compile and create an instance, select a 3D camera with
a visible scene root, then choose **Apply as sky** on the instance.
Any Post-Process graph with **Sky Direction** goes into **Sky Material**
(`garnet.sky_material3d`). This leaves the camera's final image filter in
place. Bake the graph before shipping.

- **Direction** is a unit ray in world space. Rotating the camera changes
  the view. Moving it leaves the sky fixed. Orthographic rays are parallel.
- **Height** is the ray's Y component, from −1 below to +1 overhead.
  The preset blends **Horizon** into **Zenith** up to **Gradient height**.
- **Panorama UV** maps the ray onto an equirectangular image. Connect it
  to **Scene Color → Screen UV** and use the RGB output for the sky color
  to sample the camera's Skybox. The center faces −Z. Shape previews use
  a fixed 90° view. Check the camera preview to see the actual framing.

The sky draws once behind the visible roots before lens effects. Its
**Enabled** switch restores the skybox or clear color. It changes the
background only. Environment lighting and reflection probes remain separate.

To filter a 3D view, select its **Camera 3D** in Scenes and use **Apply to
camera** on a compiled Post-Process or Sprite instance. You can also drop
the instance onto the camera's hierarchy row. **Camera Material**
(`garnet.camera_material3d`) filters the combined camera image once after
built-in lens effects and FXAA. Toggle **Enabled** to compare with the
original. The material works without **Post-Processing** and leaves other
cameras, debug views and screen-space UI alone.

Workshop and the player supply a `Scene::MaterialLibrary2D` as the fourth
argument to `MaterialAssets.publish`. It shares inherited instances across
draws. Static graphs reuse the same pass. Graphs that read time sample it
once per instance per simulation step when drawn, including manual steps
in paused Preview. Older canvas bakes without the animation flag are
treated as animated until rebuilt.

### Shipping a graph or shader

Save changes, then choose **Bake for game**. This writes a tracked
`.matprog.json` asset alongside the source. It contains the compiled
stages, reflected layout, texture bindings, render defaults, parameters and a key
for the expanded source. Create an instance and assign it to a mesh or, for
a canvas bake, to a sprite, subtree or 3D camera. The game loads the program without
invoking Slang. The player checks the two stage keys and mobile default
with Garnet Content's platform hash implementation. Existing bakes keep
their keys, and mobile players need no OpenSSL library for this check.

For a two-tier bake, desktop players use High. iOS and Android players use
each graph's **Mobile default**, initially Low. Set
`scene_manager.material_quality = "low"` or `"high"` before loading a scene
or in response to a player's graphics settings. Use `"mobile"` to restore
per-graph mobile choices or `"desktop"` for the desktop policy. Switching
refreshes the scene's mesh and canvas libraries without compiling shaders.
Reacquire any material values cached outside those libraries. Single-program
bakes are unaffected. The engine does not change tiers based on frame rate.

Click an exposed parameter to frame its node. Editing that input changes
the default for instances that inherit it. Local overrides stay in place.
The status below the graph or shader compares the current edit with the
last bake. Changing a default, texture binding, shader or inlined function
can require a new bake. Changes to inherited render settings also require a
new bake, including shadow changes that leave the shader text untouched.
Moving nodes and editing instance overrides do not. Rebuild earlier graph
bakes for these changes. Standalone legacy programs still load with their
original defaults.

Use **Check saved bakes** in the library to open the first source that
needs attention. Save edits and choose **Bake for game** to update it.
Workshop builds, Play, Releases and `garnet scene validate` / `scene build`
check saved project assets. They report `missing_bake` for a graph or shader
used by an instance without a program and `stale_bake` for a mismatched or
unversioned bake beside its source. Unused drafts need no program. Standalone
programs without authoring sources remain usable. The check covers expanded
project shaders and reflected values. Rebuild after changing the compiler
or engine shader libraries. For standalone CLI packaging, run
`garnet scene validate` first.

The same check resolves saved material instances and their parent chains,
including projects that ship only compiled programs. It checks references
on sprites, post-process subtrees, 3D cameras, mesh slots and prefab overrides or
additions. A mesh-only program on a sprite, subtree or camera reports
`missing_canvas`. A broken reference reports the scene path and node.
These checks use saved assets even when a live preview still works.

### Checking a staged package

When staging a manifest explicitly, include the baked asset with kind
`material_program`, its materials, and their textures. Run this from the
project directory after staging.

```sh
garnet scene validate --materials-manifest build/assets/manifest.json
```

The manifest path is relative to the project. Asset paths are relative to
the manifest's directory. Validation checks the project first, then resolves
materials in the staged files independently. The manifest may describe a
subset of the project. List the scenes to check as `scene` entries. Loose
project files cannot supply a missing instance, parent, program or texture.
The check uses the player's file and digest checks. It does not decode
images or exercise a GPU driver.

| Diagnostic | What to check |
| --- | --- |
| `missing_program` | Include the program for the instance schema, or register it in code. |
| `duplicate_program` | Keep one baked file per program ID. |
| `stale_package` | Restage the current project bake. The source keys differ. |
| `invalid_instance` | Check the named material's base, overrides and typed texture references. |
| `missing_material` | Include the instance named by the scene node or mesh slot. |
| `missing_dependency` | Check the manifest paths, dependencies and recorded digests. |

The standard spec run exercises document editing, program round trips and
error handling. With the shader compiler installed, set `GARNET_HOME` and
add `-Dmaterial_native` to the spec command to exercise native builds and
player loading.

To check the live editor capture on macOS with Crystal 1.19.1, add the
Metal, OpenGL and GLFW shards to the editor spec environment. With
`GARNET_HOME` set and the shader compiler built, run
`CRYSTAL_WORKERS=1 crystal spec -Dpreview_mt -Dexecution_context -Dmaterial_native -Dmaterial_gpu spec/materials_workbench_spec.cr -e "material viewport capture"`.
This renders a compiled Slang shader through the editor capture path on
both backends and checks the resulting pixels.

The flag `-Dmaterial_gpu` enables `spec/material_render_parity_spec.cr`.
Run from this shard with the workspace compiler, OpenGL, GLFW, particles,
graphics-testing and the comparison renderer on the Crystal search path.
By default the comparison uses Metal on macOS and Direct3D 12 on Windows.
Add `-Dmaterial_vulkan` to select Vulkan instead. On macOS keep GLFW on
the main thread with Crystal 1.19.1 and `CRYSTAL_WORKERS=1`, or use
`-Dwithout_mt` on a compiler supporting that flag. The test compiles and reloads a
program for each built-in graph domain, draws four instances on both backends
and checks the center pixel against the expected color. It also checks
height-blended layers and instance masks before and after packaging,
compares desktop, mobile and manually selected quality tiers, checks
color decoding on all five mesh texture bindings, and renders
a sprite, a post-processing effect chain and an animated sprite with an
auxiliary texture. For live and baked vertex graphs, the test checks a
displaced plane in the albedo, mask, depth, shadow and velocity passes and
measures its motion during a camera zoom. It also checks a time-driven
offset with a fixed camera, including a paused clock. A second test squares
a UV coordinate on a plane and checks that Vertex and Pixel yield different
center pixels in both live and reloaded materials. Terrain and decal
coverage uses the mesh interface, including per-channel changes under a
directional light and displaced terrain in auxiliary passes. Sprite tests
compare normal lighting, ambient and emission in canvas and mesh draws.
Fog volume tests measure transmission through scaled boxes, inside the
volume and at an opaque wall, including a packed density gradient.

## Loading scenes in a game

`LoaderPlugin` reads `garnet.project.json`, registers its scene assets and
installs a `SceneManager` resource, which loads the startup scene. The
manager holds several scenes at once:

```crystal
manager = world.resource(SceneData::SceneManager)
manager.load("tideweave.baloa_cove")             # replaces every loaded scene, now
manager.load_additive("caves.entrance")          # next to it, now
load = manager.load_async("tideweave.solis_vela") # next to it, built in the background
manager.activate("tideweave.solis_vela")         # once load.state.loaded?
manager.unload("tideweave.baloa_cove")
```

- `load_async` parses and builds the scene's document and entities on the
  World's `Jobs` pool, which never touches the World. `LoaderPlugin` then
  adopts the built tree at a frame boundary, at most one scene per frame.
  With `additive: false` it replaces the loaded scenes instead.
- `scenes`, `scene?`, `active`, `pending` and `streaming?` report what's
  loaded and loading. The active scene is the one `ActiveScene`,
  `document`, `instance` and `reload` use. Unloading the active scene
  activates the most recently loaded one left.
- **Preloading:** once a scene is loaded, `SceneManager` preloads the scenes
  it can switch to (the `scene` arguments of its `garnet.load_scene` and
  `garnet.ui.load_scene` actions; see `dependencies`). A later `load`,
  `load_async` or `request_load` of one of them only adopts the tree that's
  already built. Call `preload(id)` for any other scene.
- Unloading asks for a GC collection at the next frame boundary
  (`World#request_collect`, see `docs/gc.md`).

Background loading needs `-Dpreview_mt -Dexecution_context`. Without them,
jobs run inline with the same results. The garnet-scene 3D plugins prepare
models, terrain and foliage on workers too, so adopting a streamed scene
stays cheap.

### Starting a player from a manifest

For a large world, add a read-only catalog before starting the World.

```crystal
manifest = Garnet::Content::Manifest.from_json(File.read(File.join(root, "manifest.json")))
world.add_resource(Garnet::SceneData::RuntimeCatalog.new(root, manifest))
```

Use package-relative paths. Give scenes the kind `scene`, a unique ID and
an optional GUID. The manager accepts any of the three as a scene reference.
Prefab references use the registered ID. The catalog registers asset kinds
and reads shared materials, animation clips (`anim`) and state machines
(`animgraph`) at startup. Both asset IDs and package-relative paths work
as animation references. Loading or preloading a scene resolves
its manifest dependencies and opens its source on demand. For asynchronous
loads this work runs in the job. Media loaders still own the actual model,
texture and audio data, so use the names your loaders expect.

This path skips the editor database and import cache. The player needs
runtime-ready files. Omit the resource for normal editor imports,
validation and artifact generation.

## Asset database

`registry.asset_database = database` makes `Field.asset` validation and
`asset_ids` consult a `Garnet::Content::AssetDatabase` in addition to IDs
registered with `registry.asset`. Register `SceneImporter.new(registry)` with
the database to track scene documents. Its dependency hook lists placed
scene assets and asset fields, so `database.dependents(id)` finds the scenes
that use an asset. `registry.scene_assets(database)` registers every scene
asset by its logical ID. `registry.asset_references(source)` lists the
resolved `{kind, id}` references of a document, for
`database.record_references`. See the [content README](../content/README.md#asset-database).

## Data assets and tables

Data assets are typed JSON documents outside any scene: one record (game
settings) or a table of rows (items, enemies, dialogue lines). Their schema
is an `Authored` type annotated with `Data`, using the same `Property`
fields as components (entity references and action links aren't allowed):

```crystal
@[Garnet::SceneData::Data(id: "game.item", version: 1, label: "Item")]
struct Item
  include Garnet::SceneData::Authored

  @[Garnet::SceneData::Property(label: "Name")]
  getter name : String

  @[Garnet::SceneData::Property(min: 0)]
  getter price : Int32 = 10

  def initialize(@name, @price = 10)
  end
end

items = registry.load_table(File.read("data/items.json"), Item) # DataTable(Item)
items["sword"].price
items.each_with_id { |item, id| ... }
settings = registry.load_data(source, Settings) # one record
```

A table document lists rows by stable ID with sparse values; a record has
`"value": {...}` instead of `rows`:

```json
{"version": 1, "schema": "game.item", "schema_version": 1,
 "rows": [{"id": "sword", "values": {"name": "Sword", "price": 120}}]}
```

`load_table` and `load_data` register the schema on first use, upgrade
older `schema_version`s with `registry.migrate_data`, fill defaults and
report invalid values with their path (`rows.sword.price`). `register_all`
registers `Data` types with the components, so the editor knows them.

`DataDocument` edits one: `DataOperation`s (`set`, `unset`, `set_row`,
`add_row`, `remove_row`, `move_row`, `rename_row`, `replace_document`)
apply as one undoable, validated edit, the same way `Operation`s edit
scenes. `import_csv` merges a CSV file by its `id` column (field columns
by key or label, cells converted by field kind; `replace:` makes the
table exactly the CSV's rows) and `to_csv` exports one.
`JSONSchema.data(registry, id)` and `JSONSchema.data_operations` describe
both for tools. Register `DataImporter.new(registry)` with an asset
database to track data assets as kind `data`; imports reject invalid
documents and the dependency hook lists their asset fields.

## Editor binding example

The example editor and game share a Crystal registration module. The editor
loads two instances of a gate scene with different width overrides. You can
edit a width in the stock inspector or through the example plugin, change a
button's action, undo or redo edits, and save the project scene. Clicking a
gate's button exercises its runtime state during editing.

```sh
scripts/check-composition example-editor-bindings --release
"${TMPDIR:-/tmp}/garnet-editor-bindings" \
  scene-data/examples/bindings/main.json scene-data/examples/bindings/gate.json \
  /tmp/garnet-gates.json

scripts/check-composition example-binding-game --release
"${TMPDIR:-/tmp}/garnet-binding-game" \
  /tmp/garnet-gates.json scene-data/examples/bindings/gate.json
```

`project.cr` declares `Gate`, `GateState` and the toggle action's arguments
with annotations. `GateProject.open` loads the scenes through an asset
database: `gate.json` and `main.json` have sidecars with stable GUIDs and the
logical IDs `example.gate_scene` and `example.main`. Gate activations are
runtime state, so a snapshot can restore them after a relaunch.

Use `--verify` on the game executable to load the assets and exercise the
two click actions headlessly. The standalone game target also supports
loading the scene and its dependencies from a Garnet release manifest.

Plugins require `garnet-scene-data/editor` in the project's editor target.
`Garnet::Editor::Extensions` registers typed inspector controls, panels,
and commands. An inspector gets a typed value and a submit proc scoped to
its document revision. It uses the same edit and undo path as the stock UI.
See the [example plugin](examples/bindings/inspector_plugin.cr).

## Workshop editor workspace

Workshop is the native editor host in `garnet-scene-data/editor/workspace`
(`Garnet::Editor::Workspace`). The example in
[examples/workspace](examples/workspace) hosts it with the Signal Workshop
project: a 3D workshop scene, a reusable beacon and a 2D game overlay.

```sh
scripts/check-composition example-editor-workspace --release
"${TMPDIR:-/tmp}/garnet-workshop"
```

The top bar holds project commands. Scene tools live above the viewport
and Game shows preview controls. The hierarchy and Scene view share
selection. Search keeps matching entities and their ancestors visible.
Use the Scene tools to select, move, rotate, scale, pan, and orbit.
Right-drag orbits the camera (pans in 2D and front views), and middle-drag
or Shift-right-drag pans, with any tool; these come in as UI pointer events
for those buttons, so the host has no mouse callbacks. Scroll to zoom, press F to frame the selection, and press Escape to cancel
a drag. The Scene view menu switches between perspective and front views
of the same scene and can outline UI bounds. Its **View Mode** entries
show the 3D scene lit (the default) or as a renderer debug view:
Wireframe, Albedo, Normals, Depth, Overdraw, Shadow Cascades, Shader
Complexity, Roughness, Metallic, UVs, Occlusion or Emission. Debug views skip the camera's post-processing stack. The game
view always renders lit. The same modes are the `scene.view_mode.<name>` commands
(`scene.view_mode.shadow_cascades`, for example), so the command palette
and MCP's `run_command` reach them.

**Shader Complexity** (`scene.view_mode.shader_complexity`) colors meshes
by the static instruction count of their fragment program. Blue starts at
zero, red means 6,000 or more, and gray means unavailable. Select a mesh to
see its exact count and entry point. Corner marks identify the active node
even when adjacent meshes use the same shader. For several draws on one
node, the legend shows the largest known count. Clear the selection to see
the scene maximum. **Frame Largest Fragment Shader** in the view menu
(`scene.frame_largest_shader`) selects and frames the first draw with that
maximum. Counts use the embedded SPIR-V on all platforms. Use Overdraw to
investigate overlapping layers and GPU timings for actual execution cost.

In this 3D view, MCP's `get_frame_dump.shader_complexity` reports the
presented selection and pickable draws in descending instruction count
order. Each includes the scene node ID, original zero-based draw index,
fragment entry and instruction count. Unmeasured entries come last with a
null count. The report is null outside this view.

Drag a transform handle or
edit the grouped XYZ values in Inspector and press Return. Each finished
drag records one undo. F2 or a double-click renames a node in place in the
Hierarchy, Command-D duplicates and Delete removes the selection, each as
one undo. Use **Add Component** in the Inspector to attach a
registered component. The picker opens a form when the component requires
values. Each component has its own field controls and a **Remove** button.
Attachments, removals, and field edits can be undone.

The Move, Rotate and Scale handles drag along the world's axes or, with
**Local** (X), the node's own; Scale always uses the node's own axes. Move
adds a square per plane facing the camera that drags within that plane,
and Scale a square at the center that scales evenly. A drag moves, turns or
scales every selected node with a transform together (a node under another
selected node follows its parent), as one undo. In the Scene view, Shift-click
adds a node to the selection and Command-click (Control-click elsewhere)
toggles it; a plain press on a selected node keeps the selection so the drag
moves them all; a drag over empty space box-selects, in 3D by each node's
projected bounds, adding to the selection with either modifier. **Frame**
(F) fits the bounds of the whole selection and its children.
**Pivot** turns and scales around the node's origin and **Center** (Z)
around the middle of its bounds. **Snap** (S) rounds moves, angles and
scale factors to the steps in the menu beside it; `[` and `]` halve and
double the active tool's step. Snap to surfaces (Shift-S) drops a free move
onto the geometry under the pointer, and snap to vertices (V) onto the
nearest mesh vertex. The snap menu also sets the grid size (as do the
`scene.grid.finer` and `scene.grid.coarser` commands); the grid doubles its
spacing as the camera backs away. These settings are saved with the dock
layout. Gizmos act on `GizmoContext#ids` (the whole selection), so
contributed gizmos can edit several nodes at once too. The Scene view rings
the handle under the pointer, and `GizmoContext#hovered?` lets a gizmo draw
its hovered handle its own way.
Rotation follows the pointer around the gizmo's center.

**2D View** in the Scene view menu shows nodes with a `garnet.transform2d`
flat, through an editor camera: drag with Pan (or the camera-drag
gesture) to pan, scroll to zoom about the pointer, press G for a grid and F
to center on the selection. A click picks the topmost sprite (a camera by
the marker at its frame's corner), dragging a node moves it, and a drag
over empty space box-selects every node it touches. Move, Rotate and Scale
use 2D handles (`Transform2DGizmo`) with the same space, pivot and snap
settings, and drag the whole selection like the 3D ones. A scene with 2D nodes and no 3D ones opens in the 2D view, and
each scene remembers the view it was last shown in. A scene mixing 2D and
3D nodes keeps them in separate views, as Godot does: selecting a 2D node
(in the Hierarchy, say) switches to the 2D view and a 3D node back to 3D.
Reusable-scene
instances support [field and structural overrides](#instance-overrides-nesting-and-variants):
the inspector of a placed node adds and removes its components and the
hierarchy adds and deletes its children. The hierarchy marks nodes an
instance added with `+` and overridden source nodes with `*`. The inspector
says where a node comes from, with **Apply** and **Revert** for the node and
for each overridden component, **Restore** for removed components and nodes,
**Open Source Scene**, **Edit in Context** (`scene.edit_in_context`: the
source scene opens with the placing scene drawn dimmed around it, lined up
where the placement puts it and left out of picking; **Exit Context** or
`scene.exit_context` goes back with the placement selected), and on the
placement **Apply All**, **Revert All** and
**Create Variant** (a variant of the placed scene that keeps its current
overrides, written next to it). Applying saves the source scene. Edits of an
open source scene show in the scenes that place it when you switch back to
them. The `scene.apply_to_source` and `scene.revert_overrides` commands act
on the selection. An overridden field has its own **Apply** and **Reset**,
and a placement lists every override (`Document#instance_changes`), each
with **Apply** and **Revert**; MCP's `get_overrides` returns the same list
as `changes`. A placement also lists the other scenes that place its
source, and a scene asset's inspector lists every scene placing it
(`ProjectSession#scenes_placing`, from the import's dependencies; MCP's
`get_overrides` returns them as `placed_in`).

**Make Reusable Scene from Selection** (`scene.create_prefab`, or MCP's
`create_prefab` with an ID) turns sibling nodes and their children into a
scene asset written next to the open scene. `Document#extract_prefab`
makes its document: one node's subtree becomes the scene, several go under
a new root, and references between them follow their new IDs. Once the
asset is imported, `Document#replace_with_instance` puts a placement of it
where the nodes were, as one undo, so every node stays where it was.
`Document#create_prefab` does both against a registry directly.

The project's mesh, visibility and turn-action types are annotated. The mesh
has an `emission` color and a `finish` enum, which the Inspector edits with
per-channel fields and option buttons. Vectors and rotations also get one
field per component, and lists and records are edited as JSON.

Project code can register its own component schemas and pass the registry to
`Garnet::Editor::Workspace.new(..., registry: registry)`. The Inspector
builds its controls from those schemas and uses the registration's live-edit
support to decide whether to update the component in place or rebuild the
preview. Entity references use scene IDs. Configure an action in the
Inspector to edit its typed arguments. Shift-click selects a hierarchy range
and Command-click (Control-click elsewhere) toggles an entity; the click's
own modifiers decide, so hosts don't report key state. With several nodes
selected the Inspector shows each shared field, marked **Mixed** when the
values differ (a vector shows the axes the nodes share and leaves the rest
blank, and Set All keeps each node's value on a blank axis), with
**Set All** and **Reset All** (to the default, or the
inherited value on a placed scene's node), each one undoable edit through a
`Garnet::Editor::PropertySet`; entity fields included. **Pick Entity** and
the **Choose** list of a long asset field are a searchable
`Garnet::Editor::ReferencePicker` (type to narrow by name, ID or type), which
other modes can show over their own `ReferenceChoice`s. Dropping a
Hierarchy row on an entity field (one node's or the multi-object one)
points it at that node, as one undo.
An asset field names its asset by file name; **Show** reveals the asset in
the Project dock (its folder opened, its tile marked) without changing the
selection, and dropping a Project asset of the field's kind on the field
sets it, as one undo.

The Hierarchy's search box filters by `SceneData::NodeQuery`
(`Document#find_nodes`, MCP `find_nodes`): words match node IDs and
names, `t:word` a component type or label (`t:light`, `t:mesh`), and `-`
negates a term (`t:mesh -crate`); matches show in place under their
ancestors, in every open scene.

The Hierarchy is a virtualized `Garnet::Editor::HierarchyTree`: it keeps
entities only for the rows on screen, so scenes of thousands of nodes stay
cheap, and it pulls its rows from a `TreeSource` by revision, so the
selection (kept by node ID) survives every rebuild. Other modes can show
their own trees by subclassing `TreeSource`. Command-A selects every node;
Command-C, Command-X and Command-V copy, cut and paste the selected
subtrees (`Document#copy_nodes` and `#paste`, which give pasted nodes fresh
IDs and keep references between them); a paste lands after the current
node. Each row's eye hides a node (and its children) in the Scene view and
its lock stops the Scene view picking or dragging it (Alt-H, Alt-L, and
Alt-Shift-H shows everything). Hiding and locking are editor state in a
`SceneVisibility`: they leave the document, Preview and undo history alone
and are saved with the dock layout. These are the `scene.select_all`,
`scene.copy`, `scene.cut`, `scene.paste`, `scene.hide`, `scene.lock` and
`scene.show_all` commands.

Drag hierarchy items onto another to reparent every selected node (onto a
row's top or bottom edge to place them before or after it instead; a
`TreeSource` gets the `DropPlace`), or drag a beacon from
Project into Scene to place an instance. The Console can reveal the entity
involved in a validation error. The chevron at the right of each Hierarchy,
Inspector, and lower panel header collapses that panel to a strip. Use the
same control to reopen it at its previous size. **Preview** runs the authored
scene in an independent World inside Workshop, with pause and step, aspect
presets and the authored Game camera; without one it draws the scene in 2D.
The overlay button turns the rotor during preview.

The workbench sidebar and current mode occupy separate columns. Opening or
resizing the sidebar reflows the mode's nested docks. Saved proportional
layouts reserve room for the Hierarchy actions and all three axes of the
Inspector's Transform fields. Asset actions wrap inside the Inspector when
there isn't space for a single row.

Drag a panel's tab onto another tab label to stack them. During the drag,
an outlined tab shows a stack destination and a shaded pane shows an edge
split. Edge targets include the dividers between panes and the outer
workspace edges. Press Escape to cancel the drag. Compiled plugins can use
`Extensions#dock_panel` to add a dock with a stable ID; Workshop rebuilds
its content when the active document changes.

Run the executable with optional source, save, and dock-layout paths in
that order. With no arguments it opens the bundled workshop, saves to
`garnet-workshop.scene.json` in the system temporary directory, and
stores the dock arrangement in a sidecar beside the save target. Set
`GARNET_WORKSPACE_CAPTURE=shot.tga` to save the third presented frame and
exit. The Diagnostics dock records scene sync, panel updates,
layout/extraction, render/submission and swap wait; export a trace for
Perfetto or Chrome. It also lists the renderer's per-pass GPU timings
(shadow, scene, SSAO, effects and so on, plus their total), measured only
while the dock shows and refreshed about once a second or on **Sample**.
Backends that cannot measure them (OpenGL) show "GPU pass timings:
unavailable on this backend".

### UI Builder

Open **UI Builder** in Workshop or choose **Open in UI Builder** on a
screen or theme in Assets. Enter a file stem and choose **+ Screen** or
**+ Theme**. Leaving the name empty generates a unique one. New assets
live under the project asset root in `ui/`. Save other dirty documents
before adding assets because creation refreshes the project.

- Use the sidebar buttons beside **Hierarchy** and **Inspector** to
  give the canvas more room. The buttons move to the canvas header
  when both sides are closed. In the command palette, **Stack panels
  as tabs** gives each panel the full window width. **Reset UI Builder
  layout** restores three columns. **Restore previous panel layout**
  switches back to the arrangement before the last stack or reset
  command in this session. Document undo and device insets are separate.
- In the Inspector, use Tab and Shift+Tab to move between controls.
  Focus scrolls into view. Enter on a section heading opens or closes
  it and leaves focus on the heading. Tab skips closed sections' fields.
  Moving out of a field commits its edit and keeps the next control
  focused if it still exists.
- With more than six screens and themes, **Find UI** searches by asset
  reference or path. **Find theme** under **Theme** works the same way
  when there are more than six themes. Each field shows up to six results.
  Press Enter for an exact reference, exact path or a single match, or
  click a row. Clear the filter to see the current asset. **Browse screens
  and themes** opens Assets to choose a document. **Browse themes** assigns
  a theme to the current screen. Cancel returns without changing it.
- Workshop checks the active screen or theme for unsaved edits once a
  second and checkpoints it when switching assets, leaving UI Builder or
  closing the workspace. Drafts live under `.garnet/recovery/ui/`. Opening
  an asset with a draft offers **Restore** and **Discard**. Restore is one
  undoable edit. If the source changed, choose **Recover copy** to open
  the draft in a new asset. Save that copy when satisfied.
- Unsubmitted inspector text appears separately above the canvas. Check
  the value, then choose **Apply** or **Dismiss**. Apply uses the same
  validation as typing in the inspector. It requires the original widget,
  field, value, device and style state. If the field is hidden, reopen its
  section. For individual timeline keys, copy the text to the correct key
  manually. Preview samples and search queries stay out of recovery.
- Browse Layout, Content and Controls, or type a search and press Enter.
  Click to insert or drag a widget into Layers. Drop at a row's upper or
  lower edge to insert at the guide, or in the middle of a container to
  append inside it. Drag selected siblings together to keep their order.
  Up and Down shift selected siblings one step, preserving gaps. Filter
  by name or type, or copy and paste a branch. The eye toggles visibility
  in the saved layout. Locks are local to the editing session.
  Shift selects a range, and Command or Ctrl toggles individual layers.
  Edit several styles together, group siblings or delete a selection in
  one undo step. Undo and redo restore the selection and scroll positions
  during layer edits. Opening another screen or component, or modifying
  the document outside the layer editor, clears this view history.
  Large hierarchies only mount the visible rows and a buffer.
- Select on the canvas or in Layers. Both support Shift for ranges and
  Command or Ctrl to toggle layers. Each preview outlines the selection.
  Large hierarchies fill the space below the palette. Resizing keeps a
  revealed row visible until you scroll away.
  A canvas click reveals the row in Layers, opening its ancestors and
  clearing the filter only if it hides the row. For a nested component,
  the row belongs to the screen instance. Use the Inspector shortcut
  to edit the picked layer in its definition. **Screen** returns from
  a local definition to the instance with other folds and locks intact.
  For a linked definition, the shortcut opens its source document if
  the original layer still exists. Slot replacements stay with the caller.
- **Arrange layers.**
  Select visible, unlocked, absolutely positioned siblings to align their
  edges or centers in the Inspector. The gap readout measures layout units
  between adjacent bounds in visual order. With at least three layers and
  enough space, distribute equal gaps without moving the outer layers.
  Each command is one undo step. A device position override disables its
  axis. For flow children, **Edit parent** opens the layout controls.
- Select an image and open **Content**. In **Crop**, drag a corner or edge
  of the orange frame to trim the source. Drag inside to reposition the
  crop. Each release creates one undo step. Enter exact source pixels in
  X, Y, Width and Height. Resetting Width or Height extends to the image
  edge from the current origin.
- For stretchable frames, use **Slices** to drag the cyan guides or set
  the four fixed borders separately. The values are measured from the
  cropped edges. **Reset** clears only the active mode. Clear slices before
  choosing a mask. The source texture and the widget's layout stay intact.
- In **Layout**, enable **Absolute**. Use **X from** and **Y from** to
  choose physical edges. Positive X and Y measure inward, even in RTL.
  Changing edges keeps the numbers. Choose **All devices** to switch
  to a device override. Reset a pin to inherit the underlying edge.
  **Inspect** shows the effective pins and offsets for the preview.
- Drag an edge or corner handle on one layer to resize. Handles appear
  opposite the pinned edges, so the insets stay fixed. Percentage units
  and untouched dimensions are preserved. With **Guides** on, a free
  layer's moving edge snaps within five screen pixels to the closest
  sibling edge, midpoint or equal opposing gaps, then falls back to the
  eight-unit grid. The size and gaps appear in layout units at every zoom.
  Gap measurements use the nearest siblings sharing the row or column. Alt-drag
  pans, the wheel zooms and Frame centers the selection.
- Open **Typography** on a label, rich caption or control to set alignment,
  reading direction, wrapping, minimum line height and a line limit.
  The family picker appears when the project registers font sets through
  `Garnet::UI::Declarative::FontLibrary` in shared startup code.
  Set **Max lines** to show an ellipsis when text exceeds the limit.
  **Guides** draws the selected caption's baselines. Review distinguishes
  shortened text from overflow and reports missing glyphs. Clear the
  limit to inspect the complete caption at the current device width.
- In **Content**, press Shift+Enter to insert a line break in a caption
  or rich text **Markup**. Enter commits the entire edit as one undo step.
  You can also paste several lines. For a text input widget, enable
  **Multiline** first. The Inspector uses the widget's registered font
  family as a fallback for characters missing from the editor font.
- Inspector fields apply on Enter, focus loss or Save. Clear optional
  fields to reset them. Width and height show Auto, pt or %. Click Auto
  to capture the current size, then click the unit to convert between
  points and percentages using the parent's content area. Reset restores
  automatic or inherited sizing. Multi-selection marks differing local
  values as Mixed. Enter a common value or reset all in one step. Click a
  color swatch to pick a token or enter a value such as `#RRGGBBAA`.
  Padding, gap, radius and font size have a token button next to the
  field. **Find token** filters by name or resolved value as you type.
  Enter applies an exact name or a single match. With multiple matches,
  keep typing or choose one. Token edits use the field's current scope.
  Edit individual insets and borders under Constraints and Edge borders.
  The layout scope button switches sizing fields and resize handles
  between the base layout and the selected device class.
- In Edit, drag a style label marked **↔** horizontally to adjust its value
  on the canvas. Hold Shift for fine steps. The preview follows the drag.
  Release to commit one undoable edit. Losing pointer capture cancels it.
  A drag preserves percentages and respects the active device or state
  override. For layers with matching units, dragging applies the same delta
  to each starting value, clamped at the property's limits. Enter a value
  directly to replace a token or set mixed units to a common value.
- Use Shared style to extract a layer's style, apply it to other widgets,
  publish local overrides or detach a copy. Choose a theme under Theme.
  Tokens live in the separate theme asset.
- Open **Inspect** on one layer to see bounds and **Style sources**.
  Filter by property, source, token or resolved value and press Enter.
  Expand a property to see the winning rule and what it overrides.
  Reset one local, device or interaction value without clearing its
  neighbors. Shared styles and component defaults are read-only here.
- In **Appearance**, preview an interaction such as Hover or Pressed on
  both canvases. Each preview applies that paint over its device settings
  without resizing the widget. **Test** returns control to real input and
  Inspect shows the base styles until you return to Edit.
- Component creates a local reusable definition. Insert linked instances,
  override text, reset or detach. Edit the source and use the breadcrumb
  in Widgets to return. Instance changes share the screen's history.
  In a source, select a widget and choose **Expose property**. Pick a field,
  then name an input or reuse a compatible one. A string format such as
  `{}.hp` builds a binding path from an actor name. On the instance, edit
  Inputs or reset a field to inherit it. Local caption overrides take
  priority. Enter a unique name under **Save variant** to share those
  overrides, then select the variant on another instance or return to Base.
  Mark a row, column, panel or scroll view as a **Content slot**. Copy a
  layer and use **Paste content** on a linked instance to replace that
  slot's children. Restore brings back the source content.
- To reuse a component across files, save the source screen, then open
  **Component → Project components** on the destination. Choose **Link**
  beside the definition, review its dependencies and click **Apply changes**.
  Use **Insert instance** to place it. Each screen stores a complete
  snapshot so the player can load it independently. **Open** on an instance
  goes to the original definition. **Make local** removes that definition's
  link and keeps its current contents. **Detach** expands just one instance.
- After a source edit, save the library and open **Project components →
  Review linked screens**. Check the old and new values on each affected
  screen. **Apply changes** updates the drafts as one transaction.
  **Undo update** reverses the batch while it is still current.
  **Save linked screens** saves the whole affected files, including any
  earlier unsaved edits flagged in the review. The destination can also
  pull one definition with **Review update**. Use **Refresh** after adding
  or removing screens. The project scan includes open drafts.
- Renaming a source layer in Workshop preserves its identity across updates.
  Inputs, variants, content slots and overrides follow that identity.
  If an external edit replaces a layer, select a compatible replacement
  for its overrides before applying. A missing compatible layer, a cycle,
  a locally modified definition or a conflicting style blocks the update.
  Link components from their original library. Nested components should
  live in that same library. Shared style classes are copied on first use.
  Resolve divergent class values explicitly before updating.
- **Project components → Compare with saved screen** shows unsaved changes
  by widget and field, including parent changes, child order, style tokens,
  bindings and overrides. It compares authored values independently of
  display resolution. Project asset validation checks saved snapshots and
  reports `stale_ui_component` for available updates and
  `invalid_ui_component` for broken links.
- Register custom controls with `Garnet::UI::Declarative::Catalog.register`
  in both Workshop and game startup. Add a control from **Widgets → Project**.
  Its **Content** section uses the registered `properties:` definitions
  for numeric fields, text, toggles and choices. The reset arrow removes
  an override and restores its declared default. Invalid input leaves the
  document and preview unchanged. The UI shard's `examples/radial_meter.cr`
  demonstrates the registration and drawing code.
- Agents can inspect `x-widgets` in `get_document_schema`. Each widget's
  `properties` map describes project fields with their JSON type, title,
  default, optional minimum and maximum, and allowed choices. Send typed
  values to `update_node` and use null to remove an override.
- Under **Bindings**, choose a registered project model or leave the
  screen on **Inferred** to discover names from its widgets. Type a
  filter and press Enter to narrow the field and command choices. Reuse
  compatible fields, follow links to other consumers or override a sample.
  Named models also offer unused fields. **Review UI issues** opens errors
  by widget. Invalid bindings remain editable and block saving until fixed.
  Agents can discover project fields, commands and scenario names in
  `get_document_schema` under `x-models`, change the model with `set_model`
  (null restores inference) and read `binding_issues` in document metadata.
- Pick an action under **Bindings**. A typed command shows its handler and
  argument editors. Reset a single value to its project default or reset
  all arguments. Switching actions clears the old arguments in the same
  undo step. **Test → Trace** shows the action, destination, optional item
  ID and resolved arguments. Preview uses local handlers, including for
  world panels. It cannot purchase items or modify the running game.
  Agents can read each model's `definitions` in `x-models` for the destination
  and argument schemas, then set `action` and `arguments` in one `update_node`.
- For a low-health warning, open the UI shard's `examples/health.ui.json`
  and select the progress bar. Under **Content**, set **Warn below (%)**
  and use the **Warning color** swatch to choose a theme token, or enter
  a hex color. In **Test**, move the slider. The caption and fill use the
  same HP value. The example changes color below 25% and restores the
  normal fill at 25%. Reset the percentage to remove the warning.
- For settings, register a model with a `FormDefinition` as in the UI
  shard's `examples/settings_form.cr`. Open `examples/settings.ui.json`
  in a project with that registration. Under **Review**, cycle **Sample
  data** to select a scenario. **Bindings** shows the scenario's form
  values. Edit a sample to override it, then use Reset to return to the
  scenario value. Fields omitted by the scenario use the model default.
  Bind the Apply button's enabled state to
  `form.can_apply` and a label to `form.error`. The form status fields are
  read-only. Agents can inspect field defaults, ranges and options under
  each model's `form` in `x-models`.
  In **Test**, Apply accepts a valid draft for that preview and Cancel
  restores its last accepted values. Each device keeps its own copy.
  Leaving Test discards edits. **Trace** records which fields changed
  and which actions ran without including entered values. The game's
  save handler never runs in Workshop.
- For a structured inventory, choose a project model with a collection.
  Add **Content → Collection**, select its source in Content and set
  Columns, Row height and Sort by. For a responsive grid, set **Min cell
  width** in points. **Max columns** limits the count, up to 16. Review
  all devices to see the actual column count and cell width for each
  preview. Clear the minimum to restore fixed columns (default one).
  Edit the child layers as a repeating
  template. The Bindings picker offers `item.` fields inside the template.
  You can turn the template into a component and edit it with the same
  sample records. Bind a text field and the collection's Bind filter to
  the same text source. For equipment, enable Draggable and choose that
  collection under Drop collection on a button with a command.
- Switch the collection sample between Sample, 1,000, Empty, Loading and
  Error. The stress preview repeats project samples with new keys and
  requires at least one example record. Changes stay in the editor. In
  Test, navigate through the grid with the arrows or activate a tile.
  **Next UI screen** cycles through the project's screens.
- In a project using the standard 3D components, select one scene node,
  open a screen in UI Builder and run **Place screen on selected scene node**
  from the command palette. This adds **World UI** or changes its screen
  while preserving placement settings. Undo in Scenes to reverse it.
  You can also add **Rendering → World UI** in the scene inspector.
  Position the panel with Transform 3D. Its front faces local +Z.
  Pixel Width and Pixel Height control resolution and aspect ratio.
  World Width sets its physical size before parent scaling.
  For a nameplate, add **Billboard 3D** and disable **Interactive**.
- In Game Preview, click an interactive sign to see its action in the
  console. HUD controls and nearer meshes take priority. Leaving the
  sign cancels the press. Scene and Game have separate sample bindings
  and follow unsaved screen and theme edits. Preview uses the desktop
  layout and keeps game commands isolated.
- In player code, require `garnet-scene-data/world_ui` (included by
  `garnet-scene-data/runtime`). Register `Garnet::UI::WorldUI3D` once
  per world. Read the entity's `Standard3D::WorldPanel`, load its
  `screen` reference and attach `placement.mount(document, context)`
  to the entity. Supply game bindings and actions in the mount context.
  Advance and lay out each panel before extraction. Feed the camera
  projection and extracted owner/draw pairs to `WorldUI3D::PointerRouter`.
  Close the panel on unload and the registration on world teardown.
- Select a widget and open **Motion** (or run **Toggle widget animation**).
  Start with Fade, Rise, Slide or Pop. Scrub the ruler in **Keys** and use
  **Add key** to key a property at that time. A new track starts with two
  keys. Drag keys horizontally to retime them. Switch to **Curves** to
  adjust values, interpolation and tangent handles. Select one key to enter
  exact seconds and values in the inspector. The two views share
  selection and time. Changes go through the screen's undo history.
  Mute, solo and lock are local to the selected widget's editing session.
  **Remove** clears its animation.
- Use **Layout** for width, height, padding and gap in logical points.
  Siblings and hit regions follow the changing layout. A size track ends
  at the measured size of the selected widget. Use **Visual** for movement,
  rotation, scale, opacity and fill. A fill key of 0 keeps the live
  background and 1 reaches **Fill target**. Click its swatch to choose a
  theme color or enter a hex value.
- **All widgets** previews the mounted clips on one clock, independently
  of their triggers. Scrub to compare multiple widgets or click **Reverse**
  during playback to change direction at the current time. Shorter clips
  hold their final frame. Edits and mute settings apply to the selected
  widget. To exercise actual input, open the UI shard's
  `examples/route.ui.json`, enter **Test** and toggle **Show route details**
  again before the drawer finishes opening.
- Choose a Motion trigger in the inspector. **Animate on flag** lists
  boolean model fields. In **Test**, trigger the actual animation through
  input or sample values. **Review → Reduce motion** jumps to the target.
  Scrubbing in Edit leaves bindings, samples and saved layout untouched.
- In **Review**, cycle **Sample data** through the project's named scenarios.
  Compare starts linked to the primary sample, including manual edits.
  Cycle the second view's **Linked** button to compare a different scenario.
  Switching the primary scenario clears manual samples. **Long text**
  applies after resolving components, slots, overrides and sample strings.
  Issues include both devices. Page through the findings and select one
  to frame its layer on the corresponding canvas.
  Shape and mask pickers offer rectangles, circles, diamonds and triangles.
  Test uses isolated sample data. Lists
  and choice labels use a vertical bar between entries. Wire a button
  to an action or stack destination, then inspect its links in Screen flow.
  Click the canvas in Test, use Tab or arrows and activate with Enter or
  Space. The footer reports actions without calling gameplay handlers.
- To review translations, put `<language-tag>.json` (flat or nested) or
  `<language-tag>.po` in `locales/` under the project or its asset root.
  Workshop checks the project folder first and reports duplicate tags.
  Select a text widget and open **Translations** to search for a key and
  apply it through document history. The source caption stays in the asset.
- **Review → Language** uses the runtime message formatter on resolved
  widgets. **Compare** can follow that language or use another one. Source
  shows authored text. Fallback defaults to `en` if available, otherwise
  the first tag alphabetically. Change it in Review. **Long text** expands
  the translated copy. Use **Reload UI languages** after editing catalogs.
  Language choices affect the preview only. Issues identify fallback use,
  missing keys, invalid formats, missing glyphs and possible overflow.
  When formatting fails (including a missing message argument), the affected
  widget keeps its source text. Glyph diagnostics use Workshop's preview
  fonts. Verify final fonts and layout on the target device.
- To preview localized data from a registered model, add a catalog key
  `<model>.<collection>.<item ID>.<text field>`, for example
  `inventory.cargo.rope.name`. Workshop translates the samples before it
  generates the 1,000-row preview. Filters and sorting use the translated
  values. IDs, numbers and the registered source records stay unchanged.
- For attributes outside a caption, use `<model>.<expanded widget ID>.<field>`.
  The fields are `accessible_name`, `tooltip`, `empty_text`, `loading_text`,
  `error_text` and `format`. The attribute must already exist. For instance,
  a catalog entry of `"{value} pièces"` for `inventory.cost.format` preserves
  the number format in `"Coins {:.0f}"`. Missing placeholders leave the
  original format visible with a warning. Source mode skips these lookups.
- In a player, require `garnet-scene-data/ui_messages` and construct
  `Garnet::SceneData::UIMessages` with the project's `Localization::Messages`.
  Call `translate_tree(doc.root, model_name, tag)` on a fresh document before
  mounting. Pass `sample_rows(schema, "inventory.cargo", widget_id, tag)`
  to `schema.create` for the same translated samples. Both methods accept
  an optional final array of widget ID and issue message pairs. Keep using
  `MountContext` messages and locale for captions and writing direction.
- For translated rich text, **Review → Issues** lists missing and unexpected
  link destinations by widget and language. Select a warning to frame the
  caption. Workshop compares distinct targets with the authored markup or
  text. If the widget has no source copy, it uses the selected fallback
  translation when available. Reordering, restyling and repeating a link
  are fine. Registered inline icons count as link content. Use **Test**
  to check that each label leads to the intended action.
- Run **Compare writing directions** (`ui.compare_directions`) to see
  the current screen beside its opposite layout using the same language,
  sample data and viewport. This also works before adding catalogs.
  In **Review**, each language menu offers **Auto**, **LTR** and **RTL**.
  Auto uses the selected locale even if a caption uses a fallback message.
  Source defaults to left-to-right. **Match primary size** in the second
  language menu follows the primary device, rotation, DPI and size class.
  Preview choices leave the saved document untouched.
- To save an exception such as a left-to-right playback timeline, select
  the widget and choose **Layout → Writing**. **Inherit** follows the
  parent. Reset removes the local override so shared styles apply again.
  Under **Constraints**, start and end padding and margins follow writing
  direction and take precedence over the corresponding physical edges.
  **Inspect** shows the resolved direction and horizontal insets.
  Text uses its own bidirectional shaping. Artwork stays unchanged.
- **Test → Trace** opens a live inspector for the current screen. The
  command **Trace preview input** also starts Test from Edit. The latest
  64 samples group events, actions and sample writes by preview layout.
  Choose a sample to pause and inspect the hit path, target coordinates,
  focus, handler phases and timings. Widget links return to Edit and frame
  the source. For a component, the link selects its owning instance.
  Layout time covers the whole preview root, including drawing construction.
  Choose **Widget costs** to see the eight most expensive named widgets
  in that sample. **Sync** measures binding updates and layout preparation
  for each widget, excluding its children. **Paint** includes the picture
  cache lookup and any drawing commands recorded for that widget. **Solve**
  covers shared layout and measurement once for the tree. The totals include
  anonymous widgets. Both **Widget costs** and **Bindings** show each
  binding's time within **Sync**. For example, a health bar can show
  separate rows for its fill and warning color. **Updated** means that
  binding reported an update during the sample. **Unchanged** can still
  include time spent reading the field. **Show** selects the source when
  it still exists.
  Listener timings exclude deferred callbacks. Trace adds overhead and
  excludes GPU presentation. Text writes show only “Changed”. Close the
  trace or remount the screen to discard its history.
- In **Trace → Bindings**, select a sample with a field name in the
  history. If the selected sample has no writes, **Previous write**
  pauses the trace at the nearest earlier sample with a write. For each
  changed field, the inspector ranks up to eight bound layers by their
  combined Sync and Paint time in that sample. For repeated instances of
  one template layer it shows the slowest measured instance. Use **Show**
  to select the source. **Events** retains links to the full consumer list.
  A widget may read several fields, so the same timing can appear under
  multiple fields. These timings measure work on the widget during the
  sample. A binding can take effect on a later layout, and other work on
  the widget can contribute to the measurement.
- Choose **Test → Trace → Style costs** for a fresh pass over the current
  screen and device. The list ranks applied class, size and component style
  merges in microseconds, including declarations later overridden. **Show**
  frames the source layer or its enclosing instance. Select **Style costs**
  again to measure again. This excludes layout, painting and inline values
  that require no merge. Tiny samples include clock overhead.
- Choose **Test → Trace → Record** to start a playthrough from the screen's
  entry page with fresh sample data. Click controls, use keyboard
  activation, scroll a list, drag a slider or drop an inventory item. **Save** stores up to 64
  steps in a project-local JSON file under `.garnet/ui-playthroughs/`.
  Each screen or component has one recording. **Replace** updates
  it and **Discard** keeps the previous one.
  Save before changing the preview settings, which remount the screen.
- Choose another device or language and reopen **Trace → Replay**. Each
  step looks up the visible control by test ID, falling back to the widget
  ID only when the recording had no test ID. A stable, unique test ID lets
  you rename a widget without changing its recording. Replay stops on a
  missing, ambiguous or disabled target, a changed action sequence, a
  different binding write or a navigation mismatch. Use **Show** to frame
  the source when available. Inspect the paused trace for the last step.
  Replay uses preview bindings and never calls the game's action handlers.
- To replay a collection drop, use a draggable collection and a button
  accepting that collection. Keep the item ID and both selectors stable.
  Replay locates the visible cell after sorting, checks that both centers
  are reachable, then routes a drag through the preview. The item and
  destination must match before release. For new recordings, **Show**
  selects the source collection for a missing item or disabled drag, even
  if its test ID changed. A rejected drop points to the destination.
  Timed replay performs the gesture
  as one step at the recorded release time. It does not record intermediate
  pointer paths or arbitrary file drops.
- To replay a rich-text link, keep its target stable across translations.
  For example, change the caption inside `<link=port>Port Solis</link>`
  without changing `port`. Workshop resolves the recorded action against
  the current visible runs and clicks a matching text or icon. If the
  destination disappeared or no clickable point is available, **Show**
  reveals the caption. Existing recordings use the same action IDs.
- **Record** gives the canvas keyboard focus. Each handled Tab, Shift+Tab
  or arrow key records the focused control after navigation. Enter and
  Space record the control they activate. Replay follows the same route
  and checks focus before activation. A different destination stops the
  run before the next action. **Show** reveals the expected control.
  Text editing remains excluded. Recordings with keys use version 5.
  Older recordings retain their original activation behavior.
- On macOS, Workshop exposes its visible semantic controls to AppKit.
  Native button presses wake the editor even when the keyboard and mouse
  are idle. Disabled or removed controls ignore pending presses.
- On GLFW and native AppKit hosts, **Test** and **Record** give the canvas
  input focus. Use a mapped controller's D-pad to move, A to activate
  and B to dismiss a dialog or return to the previous page. Mix keyboard
  and controller input freely. Clicking elsewhere in Workshop suspends
  controller input. Click the canvas to resume. Release held buttons
  after connecting or returning to the preview.
- Controller steps use version 6 and replay without a connected device.
  The recorder checks the focused control after a D-pad move or Back and
  before activation. Live controller inputs are ignored during replay.
  The editor uses the standard button mapping. Analog stick motion and
  raw device timing are outside the recording.
- Each slider gesture counts as one step. Workshop stores up to 512
  positions relative to the track, including movement beyond its edges.
  Replay uses the current width, padding, transforms and writing direction.
  It checks the initial hit target, the value and fields written at each
  position, and whether releasing the pointer fired a click. **Stop replay**
  cancels the press.
- Scroll vertically with a wheel or trackpad. Workshop groups movements
  on the same view up to 250 ms apart into one step (up to 512 inputs).
  Scrolling against a limit without moving any view adds nothing. Select
  a scroll sample in Trace to see the destination percentage for each
  affected view. **Show** reveals the corresponding source.
- Scrolling requires version 4 or later. Each input keeps its timestamp,
  pointer position relative to the visible view and fraction of the scroll
  range for every view that moved. Replay computes the wheel distance for
  the current layout and checks which views moved, including nested views.
  A covered target or a list that no longer scrolls stops replay. A given
  percentage can reveal different items after reordering. Include an
  activation with a stable test ID to check the intended item.
- **Replay** advances one input per refresh. **Timed** preserves the
  initial wait, pauses between actions and slider holds. The button
  shows the recording duration. **Next at** shows the upcoming input
  and its time from the start. Both modes start with fresh preview data.
- Version 3 stores milliseconds from Record for each activation, slider
  position and release. Timed playback advances preview animations to
  each input time in order. A late refresh processes up to eight due
  inputs, leaving the rest for the next refresh. Actual display times
  depend on the refresh rate. Versions 1 and 2 still support fast replay.
- Check other drags, custom wheel handlers and physical controller
  mappings separately. Button activations omit the duration of the press. Text editing stops
  recording so private field contents stay out of the file. Use a
  Back button for recorded navigation. Compare the layout separately in
  **Review → Baselines**.
- **Flow** (`ui.flow`) shows the selected screen’s navigation stacks. If
  there is no stack, select a container and choose **+ Menu** to insert
  a working example with settings and a dialog. Choose a stack in the
  toolbar. Drag a button output to a page’s Open input or to Back to
  return to the previous page. Select a connection to inspect its button.
  Double-click a page to edit it on the canvas. **Set Start** chooses the
  first non-modal page shown in Test and at runtime. Selecting a hidden
  widget in Edit reveals its page without changing that entry point.
  Dragging nodes stores `flow_position` on pages and on the stack for
  Back. **Arrange** resets these positions. Connections edit the existing
  `navigate` fields and share document undo with layout edits. Renaming
  or deleting widgets updates navigation and focus links. Save checks
  resolved destinations, entry pages and incompatible dialog links.
- In **Review**, use **Compare** to cycle through a second read-only device.
  **Rotate** turns the primary device clockwise. **DPI** changes its density
  from 1× to 3×, including 1.25×, 1.5× and 1.75×. Preview snaps layout
  edges to physical pixels at that scale, as the game does. Under **Safe
  area → Insets**, enter the measured width, height and four insets in
  physical pixels for this orientation. For example, 402 × 874 points
  at 3× is 1206 × 2622 px. Apply stores the measurements in workspace
  layout, while Reset restores the preset. Choose **Match primary size** in the comparison language
  menu to use the same dimensions, density, orientation and safe area.
- Choose **Review → All devices** for a two-by-two grid of Desktop, Phone,
  Tablet and HD. Select a widget in any pane. Click a device name above a
  preview to make it the editable primary in the upper left. Rotation,
  density and Test input apply to that pane. The other three use their
  native sizes. Each pane applies its own size overrides and safe insets.
  **Fit** resets all four cameras.
- The grid shares the primary language, direction, sample data, text
  settings, guides and focus paths. Use **Issues** to jump to a widget
  on the affected device or choose a device in **Baselines** to check
  its properties or rendered pixels. Toggle **All devices** off to resume
  the previous comparison, including independent language and scenario
  settings. Closing Review also releases the extra grid previews.
- In **Review**, expand **Reading order** in the Inspector. The numbered
  list shows the primary preview’s visible accessibility nodes in the order
  Garnet publishes them, including disabled controls. Children are indented
  under semantic parents. Select a row to edit the owning widget’s name,
  role, test ID or **Read order**. Lower integers come first among siblings.
  Clear the field to restore the default of zero. The visual layout and Tab
  sequence are independent. In Test, open a modal to inspect just its subtree.
  Verify final announcements on a device with its screen reader enabled.
- **Review → Focus** draws outgoing D-pad routes for the selected control
  or the current focus in Test. Each line leaves the edge corresponding
  to the input direction. The arrow points to the destination. Cyan outlines
  mark other eligible controls. Red outlines mark controls with no route
  from the current focus or, without focus, the first eligible control.
  Click a warning under **Issues** to select that layer. Edit **Interaction →
  Focus neighbors** to reroute a direction or clear it for spatial navigation.
  The check covers the visible modal scope. Workshop skips unreachable
  warnings when a reachable virtual row can reveal further controls.
- In Edit mode, open **Review → Baselines**. Choose the primary or comparison
  preview and **Save baseline**. Change a layout, reload a translation or
  edit a theme and compare **Saved** and **Current** in the Inspector.
  Select an added or changed widget to frame it. For nested components the
  row shows the full widget ID and selects the owning instance. Removed
  widgets have no jump target. **Update baseline** asks before replacing
  the saved result and checks for external changes.
- Widget baselines are local JSON files under `.garnet/ui-baselines/`. Each
  screen, component, device, language, direction, page and named scenario
  uses its own reference. Safe bounds, text settings and forced interaction
  states also distinguish previews. Manual sample changes are compared
  against the current scenario. Saving a baseline leaves asset history
  untouched. The comparison covers visible named widgets, their clipped
  bounds, captions, solid colors, radius, opacity, enabled state and
  accessibility metadata.
- To check artwork, fonts and effects, choose **Save pixels** under
  **Rendered pixels**. This saves a separate RGBA image (`.grtf`) for
  the same preview profile. **Compare pixels** renders the preview again
  at its layout dimensions, excluding editor zoom, selection, guides and
  highlights. Both actions read back the image on demand. Compare on the
  same renderer with the same fonts for repeatable results.
- **Tolerance** cycles through 0, 2, 8 and 16. A pixel counts once if
  any red, green, blue or alpha channel differs by more than that value
  on a 0–255 scale. Toggle **Highlight** to see the original artwork.
  **Most changed bounds** links to up to five widgets. Each changed pixel
  goes to the frontmost named widget containing its center. **Update pixels**
  asks for confirmation and refuses to replace a file changed since comparison.
- Choose **Pick pixel** and click the compared preview to see the saved
  and current RGBA values. The coordinates start at the top left of the
  captured image. Δ is the largest absolute channel change. Toggle
  **Highlight** to inspect the artwork without changing the sample.
  **Layers at pixel** lists the current named bounds covering the pixel
  center, front to back. Select a row to frame that widget, even under
  a translucent overlay. Bounds alone cannot identify which draw changed.
  Choose **Done** or press Escape with the canvas focused to resume editing.
- Enable **Safe area** and open **Insets** to replace the example values
  with measured left, top, right and bottom distances in physical pixels
  for the displayed orientation. **Apply** or Enter updates all four edges.
  For devices with different landscape cutouts, rotate the preview and
  choose **Apply rotated only**. This saves a second set of edges for
  the same physical screen. **Link to original** resumes automatic rotation.
  Leave at least one layout unit at 3× density. **Reset** restores the
  selected device's defaults. Custom edges follow rotation and stay on
  their physical sides when text direction changes. They are saved per
  device in your workspace layout and leave the screen asset untouched.
- **Text** cycles through 100%, 125%, 150% and 200% of resolved font sizes
  on both previews, independently of density. **Long text** expands authored
  captions. **Focus** draws navigation links. **Issues** locates possible
  overflow, small phone targets, low contrast and unreachable stack pages.
  These checks are heuristics. Confirm results on target hardware.
- Save, undo and redo use the current UI document. In the game, instantiate
  the same `UI::Declarative::Document` with the chosen theme, fonts, values,
  localization messages and action callback in `UI::Declarative::MountContext`.
  The preview uses the authored fallback text for localization keys.

The screen schema exposes the runtime widget catalog under `x-widgets`.
The Workshop document plugin registers `ui` and `theme` with the existing
document tools. Screen operations are `add_node`, `move_node`, `remove_node`,
`update_node`, `set_style` and `set_theme`. Moves use a destination parent
and optional zero-based index after removal. Updates and styles take a
`values` object where null clears a field. Theme edits use `set_base` and
`set_token`. Both kinds support `replace_document` and revision guards.

### Sound

Require `garnet-audio` before `garnet-scene-data/editor/host` in a project's
editor entry point to enable **Sound**. The audio runtime is optional for
projects using the other tabs. The editor uses
[Kino Mixer takes](https://github.com/kino-player/kino-mixer#record-and-edit-stereo-takes)
for recording, waveform and loudness analysis, linked stem edits, A/B
playback and WAV export. [Kino patch sequences](https://github.com/kino-player/kino-mixer#patch-playback)
handle live replay, trigger capture, automation keys, timing and offline
renders. A selected passage preserves the sound leading into the selection
and stops at its end even when a later trigger is queued.
Garnet tracks asset identity, patch coordinates,
device underruns and job progress alongside each recording.

See the [Sound guide](SOUND.md) for streaming
clip auditions, waveform analysis, region looping,
[non-destructive clip editing](SOUND.md#edit-a-clip-without-changing-the-original),
[turning patch inputs into gameplay parameters and triggers](SOUND.md#expose-an-input-to-gameplay),
[mapping one parameter to several sound properties](SOUND.md#map-one-parameter-to-several-inputs),
[routing hits through branches, sequences and shuffles](SOUND.md#route-hits-between-sounds),
[dry and mixed playback of patch automation and performances](SOUND.md#preview-a-patch-before-rendering),
[offline patch rendering](SOUND.md#render-a-patch-to-a-take),
[trigger lanes with beat snapping and exact frame edits](SOUND.md#time-trigger-hits),
[capturing generated rhythms as editable hits](SOUND.md#capture-a-rhythm-from-the-graph),
[shared zoom and exact frame ranges for hits and curves](SOUND.md#zoom-the-patch-timeline),
[aligned patch tracks and lane selection](SOUND.md#compare-patch-tracks),
[copying, moving, quantizing and clearing events on selected tracks](SOUND.md#edit-passage-events-on-selected-lanes),
[beat snapping, lane quantization and loop alignment](SOUND.md#align-patch-events-and-loops-to-a-beat),
[dry and mixed loops, stem recording and take capture of a zoomed passage](SOUND.md#listen-to-a-passage),
[frame-accurate parameter curves](SOUND.md#automate-a-patch-render),
[returning to editable drafts after switching assets or loading presets](SOUND.md#return-to-a-patch-draft),
[synchronized A/B loops with peak or loudness matching and difference monitoring](SOUND.md#compare-two-patch-drafts-by-ear),
[named presets shared with gameplay](SOUND.md#save-and-reuse-patch-render-presets),
[turning a live patch performance into editable automation or a take](SOUND.md#keep-a-live-patch-performance),
[inspecting live stereo signals and trigger timing at individual nodes](SOUND.md#inspect-a-node-with-scope),
[comparing two nodes on the same playback](SOUND.md#compare-two-nodes-during-playback),
[frame-accurate take selection, cropping and undo](SOUND.md#edit-a-take-by-ear),
[waveform zoom and pan across stems](SOUND.md#zoom-a-take),
[offline loudness matching with a true peak ceiling across stems](SOUND.md#match-take-loudness),
[combined stem previews and overload checks](SOUND.md#check-stems-together),
[WAV copies of stem sums and selected ranges](SOUND.md#save-a-sum-or-range-as-a-copy),
[loop previews and end matching across stems](SOUND.md#check-a-loop-before-exporting),
[fixed-length loop crossfades and overlaps](SOUND.md#crossfade-a-loop),
[reusable insert chains](SOUND.md#reuse-an-insert-chain),
[interactive EQ and filter responses](SOUND.md#shape-a-filter-by-ear),
[compressor and limiter meters](SOUND.md#monitor-compression-and-limiting),
[stereo bus analysis](SOUND.md#inspect-a-stereo-mix),
[pre- and post-fader loudness and true peak metering](SOUND.md#compare-loudness),
up to 30 minutes of [mix recording](SOUND.md#record-a-mix), [one bus](SOUND.md#record-a-single-bus)
or [up to eight aligned stems](SOUND.md#record-several-stems-together) to WAV,
[live recording and playback diagnostics](SOUND.md#monitor-a-live-recording),
reusable distance profiles,
[3D loop placement and listener setup](SOUND.md#place-a-loop-in-a-3d-scene),
[scene loop audition](SOUND.md#audition-scene-loops),
[3D acoustic zone editing and listener audition](SOUND.md#edit-zones-in-3d),
[audible clip limits and bus priorities](SOUND.md#set-an-audible-clip-limit),
[linked fader trim](SOUND.md#trim-several-faders-together), [bus grouping and routing](SOUND.md#group-and-reroute-buses),
[multi-bus solo](SOUND.md#solo-a-signal-path), [snapshot copies, renaming and reference replacement](SOUND.md#manage-saved-snapshots),
[editable snapshot values and scope](SOUND.md#edit-a-snapshot-without-recalling-it), [reusable snapshot blends](SOUND.md#save-a-snapshot-blend),
editable fader, send and insert curves,
[mixed PCM and streamed variations](SOUND.md#choose-how-variations-load) with live gameplay intensity,
[shuffle cycles and repeat limits](SOUND.md#control-how-often-an-entry-repeats),
[voice replacement and fades](SOUND.md#decide-what-plays-when-a-group-is-full),
[streamed adaptive music stems and transition pickups](SOUND.md#design-the-change-between-states),
[playlists with waveform trimming, section splits and musical jumps](SOUND.md#arrange-a-playlist),
procedural patches with [streamed clips](SOUND.md#choose-how-patch-clips-load),
[non-destructive trims and releasable loops](SOUND.md#trim-a-clip-and-loop-its-middle),
reusable subgraphs, [held notes and release curves](SOUND.md#hold-and-release-a-note),
[sample-timed clip sequencing](SOUND.md#chain-clips-without-a-timer)
and a live audition profiler,
automation and current limits.

### Modes, plugins and commands

The editor is assembled from **modes**, the workspaces in the top bar, and
**plugins**, which modes and the editor use. Both are ordinary Crystal
classes marked with annotations and discovered at compile time
(`Garnet::Editor::PluginSet.discover`), so enabling one means compiling its
source into the editor build: a shard in the project's `editor.dependencies`
or a file in `editor.plugins` (see [garnet.project.json](../docs/project.md)).
Changing them needs an editor rebuild, which `garnet edit` does.

```crystal
@[Garnet::Editor::Mode(id: "sprites", title: "Sprites", order: 30)]
class SpritesMode < Garnet::Editor::EditorMode
  def setup : Nil
    context.commands.register("sprites.import", "Import Sprite", category: "Sprites", keys: ["mod+i"], mode: "sprites") do
      context.plugins.plugins(SpriteImporter).each { |importer| ... }
    end
  end

  def view : Garnet::Entity
    @view ||= Garnet::UI::Widgets.panel
  end
end

# A kind of plugin the Sprites mode uses.
@[Garnet::Editor::PluginKind(mode: "sprites")]
abstract class SpriteImporter < Garnet::Editor::EditorPlugin
  abstract def extensions : Array(String)
end

@[Garnet::Editor::Plugin(id: "aseprite")]
class AsepriteImporter < SpriteImporter
  def extensions : Array(String)
    ["aseprite", "ase"]
  end
end
```

- **Modes.** A mode is a subclass of `EditorMode` annotated with `Mode`. It
  gets a `ModeContext` (commands, plugins, `Extensions`, fonts, the
  console) in `#setup`, provides its root `#view`, and can handle Save,
  Undo and Redo while active. Scenes (order 10) and Code (order 20) are
  built-in modes defined the same way.
- **Plugin kinds.** A mode declares the plugins it accepts as abstract
  subclasses of `EditorPlugin` annotated with `PluginKind(mode: ...)`, and
  reads them with `context.plugins.plugins(Kind)`. Plugins of a kind whose
  mode isn't in the build are skipped, and the console lists them.
- **Plugins.** A plugin is a concrete subclass of a kind, annotated with
  `Plugin(id: ...)`. The editor itself has two kinds: `ScenesPlugin`, which
  adds docks, inspectors, commands and placeables to `Extensions` for the
  Scenes mode, and `CommandPlugin`, which adds editor-wide commands.
- **Build errors.** A mode or plugin without its annotation, or a plugin
  whose class has no kind, fails the editor build with a message naming
  it.

Every editor action is a **command** (`Garnet::Editor::Commands`) with an
id such as `scene.toggle_grid`. A command can be scoped to one mode. The
toolbar, keyboard shortcuts and the command palette (⌘⇧P or ⌘K;
Ctrl elsewhere) all run commands, as do `Workspace#run_command` and
`Extensions#command` handlers, which appear under Project. Default
shortcuts come from each command, and a user keymap replaces them per
command:

```json
{"bindings": {"workspace.save": ["mod+s", "f12"], "scene.toggle_grid": []}}
```

The keymap is `$GARNET_KEYMAP`, else `garnet/keymap.json` under
`$XDG_CONFIG_HOME` (default `~/.config`, or `%APPDATA%` on Windows). `mod` is ⌘ on macOS and Ctrl
elsewhere, and an empty list unbinds a command. Captures ignore the
keymap.

### Editor look

The editor's UI is styled by stylesheets (see the UI README): its stage
carries `UI::StyleSheet.standard` in the editor palette plus
`Workspace.stylesheet`, which styles its command buttons by marker
(`Editor::Button`, `Primary`, `Quiet`, `Danger`) and state (`:hovered`,
`:pressed`, `:focused`, `:current`, `:disabled`). The editor's UI lives in its
own World, which runs the UI systems each frame, so the scene being edited
never ticks.

### Live values in Preview

Preview and sandbox worlds receive the same `SceneData::Registry` used to
build their scene before any setup callbacks run. Plugins can resolve
streamed scenes and prefabs through `world.resource(Garnet::SceneData::Registry)`.

Inspector fields are bound to their values (`UI::ValueBinding`) and kept in
step by looking rather than being told. While Preview runs, a field shows
the running scene's value. The registry reads it back from the live
component, and its World revision (`Garnet::ComponentRef`) tells each frame
whether to read again. When game code moves something, the field follows
and glows. Otherwise the field shows the authored value. Editing a field
during Preview writes both the running entity, through the component's live
update so runtime state survives, and the authored scene, as an undoable
edit. Fields wait while you are typing in them. `Registry#live_values`,
`#live_revision` and `#write_live` are the API underneath, and a binding
registered with `read_back:` lets a component's values be read back when the
component isn't its own configuration, as for `garnet.transform3d`.

Every other edit reaches Preview too, without restarting it: after each
change the editor calls `Registry#sync_live(game, document)`, which writes
only the fields whose authored value changed onto the values the running
components hold, so values game code set survive, and patches added,
removed and moved nodes in place. An edit that needs a rebuild (a new scene
root) is reported in the console and Preview keeps running.

The **Runtime** dock shows the running world: Pause, Step, its systems in
dispatch order with their last run time and an On/Off switch each
(`Schedule#disable`), and its entities, scene nodes by id (click to select)
and entities game code spawned by name or slot. **Keep** on an inspector
component, **Keep Values** in the Runtime dock or the
`preview.keep_runtime_values` command copies the running values of the
selection into the authored scene as one undoable edit. Agents get the same
through `get_preview`, `set_system` and `keep_runtime_values`.

### Mode attachments

`EditorMode#attachment_sources` declares the actions available to other
workbench views in the current mode. The default is empty. Return one
`AttachmentSource` per supported kind (`:selection`, `:file` or `:diagnostics`).
Read the current selection inside the capture block so the snapshot reflects
the user's click. Raise `ArgumentError` with a short instruction if there is
nothing to attach.

```crystal
def attachment_sources : Array(Garnet::Editor::AttachmentSource)
  [Garnet::Editor::AttachmentSource.new(:selection) do
    sprite = selected_sprite || raise ArgumentError.new("Select a sprite first.")
    Garnet::Editor::ModeAttachment.new(sprite.name, sprite.to_json)
  end]
end
```

A snapshot contains a display name and text. Supply absolute paths in
`files` for linked project files, or `source_path` for text from an editor
buffer. Scenes and Assets expose only their own selection. Profiler and
Animation expose a recording or controller and a selection within it. Code
exposes the active buffer, selected text and diagnostics.

Supply an optional `target` built with `ModeAttachment.link(mode_id, parts)`
for a selection the user can revisit. Each part is a separate URL-encoded
identifier. `Workspace#reveal_reference` routes these links to the named
mode's `reveal_reference(parts)` on an explicit click. Resolve the identifiers
against the current project and return false before changing anything if any
target is missing or ambiguous. Return true once the selection is ready and
Workshop will activate the mode. By default a mode declines every link.

Scenes resolve a scene and entity IDs, Assets resolve GUIDs or asset IDs, and
Animation resolves a controller, layer and state names. Profiler resolves a
project recording, frame or frame range, lane, sample name and optional start
time or GPU pass index. The Agent validates Code links with its file policy
and checks the exact selected bytes in the current draft.

### Workbench sidebar

A `WorkbenchPlugin` can install a resizable right sidebar with
`context.workspace.install_sidebar(panel, poll: ->{ refresh }, close: ->{ shutdown })`.
The one workbench sidebar starts collapsed. Call `context.workspace.show_sidebar(true)`
from a global command and `show_sidebar(false)` to return the space.
Register its button with `context.contributions.toolbar_item(command, title,
sidebar: true)` to put it at the far right of the top bar. The button uses
the Inspector's open and closed icons by default. Pass
`toggle_icons: {open: active_icon, closed: inactive_icon}` to `install_sidebar`
with two `Garnet::UI::Icon` values to give a plugin a distinct symbol.
The hover label includes the mapped shortcut.
Every mode, including plugin modes, occupies the remaining width. The sidebar
stays mounted across mode switches. Keep `poll` cheap as it also runs when the
editor is idle or the sidebar is collapsed. Release background work in `close`.
Built-in text fields can keep focus while Workshop idles. The host redraws
on input, selection, composition or draft changes. A custom text input host
continues to receive frames while it accepts text.
While a field or dialog has focus, Preview releases held controls and leaves
keyboard input to Workshop. Controls resume with the first key after focus
returns to the Game dock. Command-modified shortcuts for global toolbar
contributions work in text fields and Preview, except during modal dialogs.

### Context and contributions

Modes and plugins reach the running editor through their
`Editor::Context` (`EditorMode#context`, or the argument of
`CommandPlugin#register` and `WorkbenchPlugin#contribute`):

- **Editor state:** `document`, `session`, `assets`, `registry`,
  `selection` and `select(ids)`. These are read when needed: compare
  `document.revision` or `selection` with what you saw last frame.
- **The basics:** `commands`, `plugins`, `extensions`, `font`, `log`,
  `report` and `switch_mode`.
- **`contributions`** adds to the editor's UI:

  | Call | Adds |
  |---|---|
  | `menu_item(:workspace or :entity, command, label)` | a command in the More menu, or the inspector's Actions menu for the selected entity |
  | `toolbar_item(command, label, mode:)` | a top-bar button, shown in one mode or always |
  | `status(id) { text or nil }` | status-bar text, read every frame |
  | `overlay(id) { \|overlay\| ... }` | drawing over the Scenes viewport, with its canvas, projection, scene and selection; one that raises is logged and turned off |
  | `open_with(kind, title) { \|asset\| ... }` | an "Open with" button in the asset inspector for assets of that kind |
  | `settings_page(id, title, schema)` | a page under More → Settings, edited with the inspector's controls |
  | `gizmo(id, component, draw:, drag:)` | handles drawn over the Scenes viewport for a selected node with that component; dragging one runs a `GizmoDrag` |

- **`setting(page, key)`** reads a settings value, or the field's default.
  Values are kept per project in `.garnet/settings.json`.
- **`jobs`** runs long work off the editor thread (see
  [Background jobs](#background-jobs)).
- **`open_sandbox`** and **`close_sandbox`** give a mode a throwaway
  world to try assets in (see [Sandbox stages](#sandbox-stages)).

A `WorkbenchPlugin` is the plugin kind for UI contributions. It runs after
commands are registered, so its menu items and buttons can name any
command:

```crystal
@[Garnet::Editor::Plugin(id: "game.paths")]
class PathTools < Garnet::Editor::WorkbenchPlugin
  def contribute(context : Garnet::Editor::Context) : Nil
    context.contributions.menu_item(:workspace, "game.paths.rebuild")
    context.contributions.status("paths") { "#{PathCache.count} paths" }
    context.contributions.overlay("paths") { |overlay| PathCache.draw(overlay) }
  end
end
```

A gizmo's `draw` gets a `GizmoContext` each frame: the node, its world
`matrix`, the tool's `space`, `pivot`, `center` and `snap` settings, a
`scale` that keeps handles a steady size on screen, and drawing helpers
(`line`, `ring`, `dot`). It registers each draggable point with
`handle(id, point)`. When one is pressed, `drag` returns a `GizmoDrag`
whose `move`, `commit` and `cancel` the viewport calls. `FieldDrag` turns a
drag into one undoable edit of a number field, clamped to its range. The
built-in Move, Rotate and Scale gizmo (`TransformGizmo`) uses the same
interface. A light's range handle:

```crystal
context.contributions.gizmo("game.light-range", "garnet.light3d",
  draw: ->(gizmo : Garnet::Editor::GizmoContext) {
    range = gizmo.value("garnet.light3d", "range").try(&.as_f.to_f32) || 8_f32
    gizmo.ring(gizmo.center, range, Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32), Garnet::Color::WHITE)
    gizmo.handle("range", gizmo.center + Garnet::Math::Vec3.new(range, 0_f32, 0_f32))
    nil
  },
  drag: ->(gizmo : Garnet::Editor::GizmoContext, _handle : String, _start : Tuple(Float32, Float32)) {
    Garnet::Editor::FieldDrag.new(gizmo.document, gizmo.id, "garnet.light3d", "range") do |point|
      gizmo.plane_point(point).try { |hit| (hit - gizmo.center).length.to_f64 }
    end.as(Garnet::Editor::GizmoDrag?)
  })
```

A gizmo that raises is logged and turned off.

`ModeContext` remains as an alias of `Context`.

### Background jobs

Bakes, simulations, batch processing and imports run as jobs on
`Context#jobs`, an `Editor::JobRunner`:

```crystal
job = context.jobs.submit("Bake lightmap", category: "bake") do |progress|
  texels.each_with_index do |texel, index|
    progress.check! # raises JobCancelled once someone cancels
    bake(texel)
    progress.report(index / texels.size, "#{index} of #{texels.size} texels")
  end
  lightmap
end
job.on_success { |lightmap| apply(lightmap) } # on the editor thread
job.on_failure { |error| context.report(error) }
```

- **Off the editor thread, results on it.** The work gets its inputs up
  front and must not touch documents or worlds. It runs on a
  `Garnet::Jobs` pool of the runner's own in multithreaded builds (so long
  jobs never hold up `World#par_query` on the shared pool), else on a
  thread per running job. At most `max_running` (2) run at once; the rest
  wait in order. The editor calls `JobRunner#poll` every frame, which
  delivers finished jobs: their state, `result` and the `on_success`,
  `on_failure` and `on_finish` callbacks, all on the editor thread.
- **Progress and cancellation.** `JobProgress#report(fraction, message)`
  updates a job's progress (0 to 1). `Job#cancel` stops a queued job from
  starting and makes running work see `progress.cancelled?`; work that
  checks it ends `Cancelled`. A job is `Queued`, `Running`, `Succeeded`,
  `Failed` (with `error`) or `Cancelled`.
- **In the editor.** The status bar shows the running job's title, progress
  and message; clicking it opens the Jobs popup, which lists running,
  queued and the 20 most recent finished jobs with Cancel buttons. The
  commands `jobs.show`, `jobs.cancel_all` and `jobs.clear_finished`, and the
  MCP tools `list_jobs`, `get_job` and `cancel_job`, do the same. Finished,
  cancelled and failed jobs are logged to the console. Closing the editor
  cancels its jobs and waits for them.
- `JobRunner#wait(timeout)` polls until every job finishes, for headless
  tools and specs.

### Sandbox stages

Modes that try out one asset (Props, Characters, Physics, Controls & Feel,
VFX, Look Dev) open a sandbox stage instead of editing the user's scene:
a throwaway Preview World with a floor, a sky and a sun, an orbit camera
and an optional test pawn.

```crystal
stage = context.open_sandbox(pawn: true)
crate = stage.place("props.crate", position: Garnet::Math::Vec3.new(0_f32, 0_f32, -3_f32))
stage.frame(crate) # point the camera at it
stage.start        # simulate
panel << context.sandbox_view(stage)
# later
context.close_sandbox(stage)
```

- **A scene that is never saved.** `SandboxStage#document` is an ordinary
  scene document, so `place` (a scene asset, or a node built in a block),
  `move`, `remove` and `clear` are undoable scene edits. The stage's own
  nodes (`sandbox.floor`, `sandbox.environment`, `sandbox.sun`,
  `sandbox.camera`, `sandbox.pawn`) can't be removed or reused.
- **Only registered components.** The floor uses `garnet.terrain3d` and
  `garnet.collider3d`, the sky `garnet.environment3d`, the sun
  `garnet.light3d`, the camera `garnet.camera3d` and the pawn
  `garnet.character_controller3d`, each only when the registry has it
  (`Standard3D.register` and `World3D.register` provide them, and
  `garnet-physics3d-scene/scene_data` the collider).
  `garnet.transform3d` is required, and so is the controller for a pawn.
- **Simulated like Preview.** `start` builds the document into a World of
  its own, with the World plugins the editor host uses for Preview
  (`Workspace#sandbox_world_setup`), physics simulating when
  `garnet-physics3d-scene` is loaded. The editor calls `advance` on every
  open stage each frame: edits reach the running World through
  `Registry#sync_live` (or rebuild it when they can't), then it simulates
  the frame's time (at most `MAX_STEP`) unless `paused?`. `step` runs one
  fixed step, `restart` starts over from the document, `stop` throws the
  World away.
- **Camera.** `orbit(yaw, pitch)`, `pan(right, up, forward:)`,
  `zoom(factor)`, `look_at(point, distance)`, `frame(id)` and `frame` (the
  newest placed asset, else the pawn) steer the camera around its `focus`.
- **Drawing and input.** `Context#sandbox_view(stage)` (and
  `Workspace#sandbox_view`) is a panel that
  draws the running stage through its camera with the viewport's renderer
  (`WorkshopViewport#render`), the way the game view draws Preview, and
  steers the camera from its UI events (`SandboxInput`): drag (or Alt-drag)
  and right-drag orbit, Shift-drag, middle-drag and Shift-right-drag pan,
  Command-drag (Control-drag elsewhere) dollies,
  the wheel zooms, F frames, the arrow keys pan along the ground (Alt to
  orbit) and `=`/`-` zoom, at the scene viewport's rates. Keys reach it
  while it has focus; others, and chords with Command or Control, fall
  through to the editor's shortcuts. `SandboxInput#attach` gives any panel
  the same bindings.
- Closing the editor stops every stage. Outside the editor, create a
  `SandboxStage` with a registry and call `advance` yourself.

### Open a project

Workshop opens a [`garnet.project.json`](../docs/project.md), the same file
the `garnet` CLI builds from:

```sh
scripts/check-composition run-editor-workspace --release
```

The [sample project](examples/workspace/garnet.project.json) keeps its
scenes in `scenes/`, its `assets.roots` entry. That directory is a
`Content::AssetDatabase`: each asset's `.garnet.json` sidecar holds its GUID,
kind, logical ID and import settings, and `scenes.start` names the startup
scene by ID, GUID or path. Set `GARNET_WORKSPACE_PROJECT` to open another
project directory with the sample registry. Projects with their own schemas
compile a host with `garnet-scene-data/editor/workspace`, a `ProjectSession`
and a registry factory shared with the game. Extra `Content::Importer`s can
be passed to the session; the scene importer checks the document envelope.

With several scenes open, the Hierarchy lists all of them:
- the scene being edited first, under its own header;
- then every other open scene with its nodes.

The open scenes also show as tabs over the Scene view, with a `•` on each
one that has unsaved changes: click a tab to switch, and its × to close the
scene. Closing a scene with unsaved changes asks first: Save, Don't Save
or Cancel. Scenes that place a scene closed without saving show it as
saved again, and a scene saved and closed reopens from its file before
the next import. The `scene.close`, `scene.close_discard` (no question),
`scene.next_tab` and `scene.previous_tab` commands do the same. The strip is a `Garnet::Editor::DocumentTabs` fed by a
`DocumentTabSource`, which other modes can use for their own documents.

A trailing `*` marks unsaved changes. Choosing a node in another scene makes
that scene the one being edited and selects the node, so you can work on two
scenes without switching tabs; double-clicking a scene's header switches
without selecting anything. Each scene keeps its own undo history, and
**Save All** writes every scene. Clicking another scene's header collapses it.

Use Project to search assets, track a file under the asset root, move an
asset, or refresh after external changes. Moving keeps the GUID and ID, so
scenes that place the asset stay valid. Imports run on a worker and publish
to open scenes only after rebuilding them; a failed import keeps the
previous documents and artifacts, and a rejected new asset loses its
sidecar again. Select an asset to see what it uses and what uses it. Scenes
open in separate tabs. Save All writes dirty scenes. Save detects external
file changes and keeps a recovery draft, which **Restore Draft** applies as
one undoable edit. The artifact cache, recovery drafts, builds and layout
live under the project's `.garnet` directory.

The profile menu lists each target as a Development and Release build and,
on desktop, a Bundle. **Build** saves open scenes and runs `garnet build`
(or `garnet bundle`) on a worker process; a failed build keeps the previous
player. **Play** builds and starts the actual game in its own window with
`GARNET_PROJECT` (the project directory), `GARNET_SCENE` and
`GARNET_SCENE_SOURCE` (a snapshot that can include unsaved edits). The player
is an independent process: nothing flows back to the editor but its log and
exit status, and it has no channel through which the editor or anything else
can change it. To see edits live, use **Preview**, which runs the scene inside
the editor. **Restart Player** rebuilds and starts a fresh player. The build
tool is `GARNET_CLI`, the checkout's `scripts/garnet`, or `garnet` on PATH.

### Profiles, restarts and the session

`editor.profiles` in `garnet.project.json` names sets of modes and plugins
for a role, and `garnet edit --profile NAME` (or `editor.profile`) picks one:

```json
"editor": {"profile": "level", "profiles": {
  "level": {"label": "Level design", "modes": ["scenes", "data"], "plugins": []},
  "code": {"label": "Code", "modes": ["scenes", "code"]}}}
```

The host reads the choice from `GARNET_EDITOR_PROFILE` and builds its
`PluginSet` with `restrict(profile)`: other modes and their plugins are left
out (`excluded`), and an empty list keeps everything. The Scenes mode always
stays. `get_state` reports the profile.

**Rebuild Editor** (`editor.rebuild`) saves everything and exits with
`CLI::EDITOR_RESTART_EXIT` (75), so `garnet edit` rebuilds the editor with
the project's plugins and starts it again. When a rebuild fails, or the new
build crashes at startup, `garnet edit` starts the last good build with
`GARNET_EDITOR_BUILD_ERRORS` naming the log, and the console shows those
errors (`show_build_errors`). A broken plugin never takes the editor away.

When the project's game sources change (the editor checks its `.cr`
files every second, skipping `lib`, `spec` and build output), the toolbar
offers **Rebuild Editor**, which compiles the new code into the editor so
Preview runs it. A running Preview survives the restart.
`Registry#preview_snapshot` saves its runtime state and the live values of
its components to `.garnet/preview-resume.json`, and `resume_preview` plays
the same scene again and restores them with `Registry#restore_preview`.
This is the only place game code reloads: player builds are final and
never reload or take edits.

Closing the editor saves the session with the layout in
`.garnet/workspace.json`: the open scenes, the active one, the mode, the
selection and the open code files. The next start reopens them
(`restore_session`); a scene named on the command line stays active.

Any project's editor build runs the same scene commands without a window,
with the project's own component types. `garnet scene` builds the editor
and runs them, printing JSON:

```sh
garnet scene list
garnet scene validate
garnet scene apply edits.json --dry-run --scene workshop.main
garnet scene build desktop-gl-release
```

The example host takes the same commands as flags:

```sh
editor="${TMPDIR:-/tmp}/garnet-workshop"
project=scene-data/examples/workspace
"$editor" --project "$project" --list
"$editor" --project "$project" --validate
"$editor" --project "$project" --build desktop-gl-release
"$editor" --project "$project" --scene workshop.main --apply edits.json --dry-run
```

`edits.json` is a JSON array of [operations](#edit-operations-and-undo), for
example `[{"op":"rename","node":"rotor","name":"Main rotor"}]`. Omit
`--dry-run` to save. One rejected operation rolls back the batch. These
commands use the same registry and document transactions as Workshop.

### Captures and Windows

`GARNET_EDITOR_CAPTURE=DIR` renders the editor in a hidden window and saves
`DIR/editor.png`. `GARNET_CAPTURE_FRAMES=N` (with `GARNET_CAPTURE_DIR`,
default `garnet-captures`) instead runs the interactive editor, visible and
with its render thread. Even when the scene is idle, the editor keeps
drawing until it can save frame N as `editor-frame-0000N.png` and quit.

`Garnet::Editor::Host` programs against the backend-neutral `garnet-platform`
window and UI input contract (`Garnet::Platform::Window` / `UIInput`), so the
editor builds uniformly across first-party OS hosts (`-Dgarnet_host_appkit` on
macOS, `-Dgarnet_host_win32` on Windows, `-Dgarnet_host_wayland` on Linux) as
well as `-Dgarnet_host_sdl3` and `-Dgarnet_host_glfw` (the standalone fallback).
On macOS Metal builds (`-Dgarnet_backend_metal`), `MetalLayerPresenter` presents
directly into any host's `CAMetalLayer` via `Garnet::Metal::Renderer` on the
dedicated render thread.

On Windows, `garnet edit` needs the MSVC toolchain, GLFW and the vcpkg
libraries (`vcpkg install "harfbuzz[core]" fribidi libunibreak tree-sitter
--triplet x64-windows`, with `installed\x64-windows\lib` on
`CRYSTAL_LIBRARY_PATH` and `installed\x64-windows\bin` on `PATH`); see
`garnet doctor`. Build and Play run the checkout's `.garnet\bin\garnet.exe`
(made by `scripts\garnet.cmd`) or `garnet` on `PATH`, and players are
published to `.garnet\bin\<executable>-<profile>.exe` with their DLLs.
CI covers this end to end on a GPU-less runner with Mesa llvmpipe.

### Asset browser

With a project open, the Project dock browses its assets: folders from the
asset paths (with a path bar back up), a kind filter, and a thumbnail grid
or a list. Search shows matches from every folder and takes the asset
library's query language (`AssetDatabase#find`: words, `kind:`, `ext:`,
`in:`, `uses:`, `usedby:`, `is:used|named|failed|stale|missing`, `-` to
negate), as the Assets mode does; an invalid query says why. Thumbnails
come from each importer (`AssetDatabase#thumbnail`) in the
`Graphics::Thumbnail` format, made in the background by the
`ThumbnailCache` every mode shares (`Context#thumbnails`); a tile shows
its kind's initial until its thumbnail is ready. Linked format shards
make them for textures and for models. Thumbnail jobs are routine
(`Workspace#routine_job?`): the status bar and console leave them out.
Selecting an asset shows its thumbnail and, under **Import Settings**, the
fields its importer declares (`Content::SettingField`); changing one writes
the sidecar and reimports in the background (`ProjectSession#update_asset_settings`).
Projects use every importer their editor build links
(`AssetDatabase#register_defaults`). The same actions run headless as
`garnet asset list|import|move|reimport|settings` and over MCP as
`list_assets`, `set_import_settings` and `reimport_asset`.

### Asset library services

The built-in Assets mode, the Project dock, the MCP
server and the CLI share these host services. The search, reference
graph, moves and import log come from `Content::AssetDatabase` (see the
content README):

- **Import settings as a document.** `ProjectSession#import_settings(id)`
  opens an asset's sidecar settings as an `ImportSettingsDocument`
  (`set`, `unset`, `set_platform`, `unset_platform`, `replace`), checked by
  its importer (domain code `invalid_setting`). Its reference is the
  sidecar's asset path (`#sidecar_reference`, such as
  `textures/hero.png.garnet.json`), which works anywhere a document
  reference does: `#document`, `#transact`, `DocumentTarget` and the MCP
  document tools. Edits are undoable and unsaved until saved; saving
  writes the sidecar, and `#poll` then reimports once every document is
  saved (`#reimport_requested?`).
- **Keeping the last good import.** `Project#prepare` falls back to an
  asset's last good artifact when its new import fails, so one broken asset
  no longer blocks a refresh. `ProjectSession#import_failures` lists the
  assets whose latest import failed; an asset that never imported still
  fails the import with an `ImportFailure` naming it (`#import_error`).
- **Sparse sidecars.** Sidecars keep only settings that differ from their
  importer's defaults, and editing one value never pins the rest:
  `ImportSettingsDocument` checks every edit with the importer, which drops
  default values. `garnet asset list` and `list_assets` report `settings`
  (the sidecar's) and `effective_settings` (what the asset imports with),
  plus its `labels`.
- **`AssetOperations`** (`Context#asset_operations`): batches of
  `set_settings`, `set_platform_override`, `replace_settings`, `move`,
  `rename`, `trash`, `restore`, `reimport`, `move_folder`, `rename_folder`,
  `set_labels`, `replace_labels`, `apply_preset`, `compact_settings`,
  `add_files` and `remove_files`, applied all or nothing as one undo step
  (`#undo`, `#redo`, `#revision`). Moves (of assets or whole folders) keep
  GUIDs and IDs and rewrite references by path; `#plan` lists what a batch
  would change, for confirmations; trash refuses while other assets depend
  on the asset unless `force`. Labels live in sidecars and are searchable
  with `label:`. `add_files` copies files or folders from outside the
  project (an OS drop) into an asset folder and imports them in the
  background; undoing it moves the copies to `.garnet/trash/removed`.
  `#details` and `#status` describe an asset for tools, and
  `#reimport_in_background` reimports on the job runner. Errors carry
  domain `assets` codes (`AssetOperations::ERROR_CODES`). Headless:
  `garnet asset find QUERY` and `garnet asset operations FILE [--dry-run]`.
- **Presets and collections.** `ProjectSession#asset_library` opens
  `garnet.assets.json` at the project root (not shipped) as an
  `AssetLibraryDocument` (`set_preset`, `remove_preset`, `set_collection`,
  `remove_collection`, `replace`): import presets are named settings for
  one importer kind, checked by it, which `apply_preset` copies into
  sidecars; collections are saved searches. It is an ordinary document
  reference, so transactions, `DocumentTarget` and the MCP document tools
  edit it.
- **Validators and problems.** A `Validator` plugin (editor-wide, so the
  CLI runs it too) reports `AssetProblem`s: a severity, a stable code in
  its domain, the asset and quick fixes made of asset operations.
  `AssetValidation.run` runs them all (`Context#asset_problems`), and
  `AssetValidation.filter` narrows them (`severity:`, `code:`,
  `validator:` and words). Built in: `assets.references`
  (`unresolved_reference`), `assets.imports` (`import_failed`, fix:
  reimport) and `assets.sidecars` (`pinned_defaults`, fix:
  `compact_settings`; `orphan_sidecar`, fix: delete it). Headless:
  `garnet asset problems [QUERY]`; `garnet asset migrate` compacts every
  sidecar that repeats defaults.
- **Asset previewers.** An `AssetPreviewer` plugin (Assets mode) shows one
  kind of asset in the Preview panel: `#previews?` claims it, `#open`
  returns an `AssetPreview` (view, per-frame refresh, close), and
  `AssetPreviewer.for` picks the highest `#priority`. Built in: images
  (`assets.preview.image`, full size through `Context#load_image`) and
  models and scenes on a sandbox stage with an orbit camera
  (`assets.preview.stage`, through `Context#sandbox_view`).
- **Dragging assets between panels.** `AssetDrag` names the payloads
  (`AssetDrag::ASSETS`, GUIDs; `AssetDrag::FOLDER`, an asset folder) a
  `UI::Draggable` carries, makes one (`AssetDrag.payload`), resolves it
  (`AssetDrag.entries`) and refines a `UI::Droppable` by kind
  (`AssetDrag.accepts`). One router routes the whole window, so a drag
  from the Assets mode lands anywhere: hovering a mode's tab opens that
  mode; the Scenes viewport places dragged scenes (instances) and models
  (nodes with `garnet.model3d`) where they land; a hierarchy row places
  them under its node (`TreeSource#drop_kinds`, `#accepts_drop?` and
  `#drop_payload` let any tree take drags); and an asset reference field
  takes one asset of its kind. Each is one undoable edit. The workspace
  draws the drag's label beside the pointer (`Workspace#drag_session`),
  and files dropped from the OS where no panel takes them go to the asset
  root (`Workspace#drop_files`).
- **`AssetPicker`** (`Context#asset_picker`): a reference field asks for an
  asset with `Context#pick_asset(label, kinds:) { |reference| ... }`; the
  editor switches to the picker's `provider` mode, which answers with
  `Context#choose_asset` (or `#cancel_asset_pick`) and switches back. The
  Scenes inspector's asset reference fields show **Browse** when a
  provider is registered.
- **`ThumbnailCache`** (`Context#thumbnails`): textures for asset
  thumbnails, made on the job runner from `Content::ThumbnailTask`s and kept
  by their key. `#texture` returns nil until one is ready; `#revision`
  says when to look again.

### Code mode: language server and debugger

The Code mode edits the project's files with `garnet-code-editor`. The
first time it opens, the editor host starts crystalline (or
`GARNET_CRYSTALLINE`) for `.cr` files. It starts from the project directory
with the `CRYSTAL_PATH` that `garnet env` reports, so it resolves the
project's shards. crystalline needs a `shard.yml` at the project root whose
`crystalline.main` names the file to type-check (`garnet new` writes one);
the editor logs a hint when it is missing. It checks saved files, so errors
show after a save, inline and in the gutter, hover shows types,
completion merges the server's suggestions, and **Go to Definition**
(F12, or mod+click) opens the target. The **Start Language Server** and
**Stop Language Server** commands control it. Hosts can supply another
server with `language_server_factory`.

Clicking the gutter toggles a breakpoint. When **Play** starts the game
with breakpoints set, the debugger (lldb-dap, through
`debugger_factory`) attaches to the player and the debug panel opens under
the code. It shows the stack and variables, and the current line is
highlighted. **Continue** (F5), **Pause** (F6), **Step Over** (F10),
**Step In** (F11) and **Step Out** (shift+F11) control it. **Attach Debugger
to Player** and **Detach Debugger** attach and detach by hand, and
detaching leaves the game running.

### Data mode

The **Data** mode lists the project's data assets (kind `data`). Opening a
table shows its rows in a grid; the selected row's fields are edited on the
right with the inspector's controls, with buttons to add, rename, move and
remove rows and to import a CSV file from the project (merging by `id`, or
replacing every row). A record shows its fields directly. **Create** writes
an empty table or record of a registered data schema and tracks it
(`ProjectSession#create_data`). Every edit is validated and undoable;
**Save** (`data.save`) writes the open data assets. The session opens
them with `ProjectSession#data` and saves them with the scenes in `save_all`.

### Editable asset documents

Any editor plugin shard can contribute a new editable text asset kind
(`.spritesheet.json`, `.tileset.json`, `.anim.json`, `.mixer.json`, …) so it
shares revision-checked operations, undo/redo, validation, JSON Schema export,
the CLI (`garnet asset apply|validate|schema|kinds`) and the editor MCP server
with scenes and data tables:

1. Subclass `Garnet::SceneData::AssetDocument` (`kind`, `revision`, `tree`,
   `to_json`, `apply_json`, `validate`, `undo`, `redo`, `can_undo?`, `can_redo?`).
   `DataDocument` implements this contract for `"data"` and `"material"`.
2. Subclass `Garnet::SceneData::DocumentType` (`kind`, `open`, `document_schema`,
   `operations_schema`, and optionally `create_blank` and `importer`).
3. Register it through an annotated `Garnet::Editor::DocumentPlugin`:

```crystal
@[Garnet::Editor::Plugin(id: "sprites.documents")]
class SpriteDocuments < Garnet::Editor::DocumentPlugin
  def register(documents : Garnet::SceneData::DocumentRegistry) : Nil
    documents.register(SpriteSheetDocumentType.new)
  end
end
```

`PluginSet.discover.document_registry` collects every compiled-in
`DocumentPlugin` automatically for both `Host.run` and headless commands:

```sh
garnet asset kinds
garnet asset schema spritesheet
garnet asset schema spritesheet --operations
garnet asset validate [ID]
garnet asset apply ID edits.json [--dry-run] [--revision N]
garnet asset schema spritesheet --errors
```

#### Animation clips and graphs

Use **Animation** in the editor to author clips on the dopesheet or in
the curve editor, record a pose, and preview state transitions. The
stage previews a model independently of Play. Saving, undoing and
redoing operate on the active clip or graph.

The animation library shows controllers with their clips, durations and
unsaved changes. Search by name, expand a controller, then click a row to
open it. Click inspector headers to fold sections while editing. The
transition list opens the matching arrow and shows why a rule is waiting.
Layer weight can be dragged or typed as a number from 0 to 1.

Use **+ Track** to search writable properties on registered live components.
Numeric channels interpolate. A held key stores a typed JSON `literal` and
switches at its key time. Use held keys for visibility, text, enums, asset
IDs and structured values. The inspector checks the field's shape. References
also need to exist on the playback target. The animator cannot key itself.
Select a key to enter a time in seconds or frames. The clip's `frame_rate`
(default 30) sets stepping and snapping, while saved key times use seconds.

Choose **Drive…** on a selected numeric key or the branching icon beside
a property track. Pick a target with the same channel
count. For example, one glow track can also control light intensity.

```json
{"op":"set_link","source":"demo.lantern.glow","target":"garnet.light3d.intensity","scale":2.0,"offset":0.1}
```

Each output channel equals the source times scale plus offset. Links can
branch or chain. Cycles, missing sources and duplicate writers fail the edit.
Remove downstream links before deleting a driver. Links belong to the clip
and resolve before layer mixing. They do not change unrelated scene values.

In a controller, double-click a clip state to open its clip. Click an arrow
to inspect rules in evaluation order. **Earlier** and **Later** reorder
them across the layer. **Preview fade** pauses and samples the transition
without consuming triggers. **Live** restores the evaluated pose. Play
resumes the state machine. The Parameters panel separates temporary values
from defaults. **Reset** restores the default and **Use live** saves it.

Blend states use float parameters. Browse clips, set thresholds or XY
positions and drag the preview to try weights. **Blend** mixes continuously,
**Nearest** chooses one clip and **Sync phase** uses the first sample's
cycle to align the chosen clip. The last two are useful for sprites.

Attach `garnet.animator` to a scene node to use the result. Set `clip`
to a clip asset reference or `graph` to a state machine. When both are
present, the graph takes precedence. `autoplay`, `speed` and `loop` control
playback. For a custom plugin list, install `SceneData::AnimatorPlugin`
after schema registration. It can drive transforms and properties
exposed by registered components.

`"anim"` (`.anim.json`, `AnimClipDocument` over `Animation::PropertyClip`)
and `"animgraph"` (`.animgraph.json`, `AnimGraphDocument` over
`Animation::AnimationGraph`) are built in, like `"data"` and `"material"`,
so the Animation mode, Cinematics, `garnet asset` and MCP agents share one
operation set. Every batch is atomic and one undo step; failures name the
operation (`operations.N`) and carry domain codes (`unknown_track`,
`unknown_key`, `unknown_marker`, `unknown_state`, `unknown_layer`, …).

- Clips support `set_name`, `set_duration`, `set_loop`, `set_frame_rate`,
  `set_link`, `remove_link`, tracks (`add_track`,
  `set_track`, `rename_track`, `remove_track`); keys (`set_keyframe`,
  `remove_keyframe`, `set_pose_key` to key several tracks at one time,
  and `remove_keys`, `move_keys`, `scale_keys`, `set_easing`,
  `set_tangents`, `paste_keys` over `[{path, time}]` key lists, built on
  `Animation::ClipEdits`); events (`add_event`, `remove_event`,
  `set_events`) and named markers (`add_marker`, `set_marker`,
  `remove_marker`, `set_markers`). `AnimClipDocument.operations(from, to)`
  turns an edited copy of a clip into the batch that stores it.
- Graphs: parameters (`set_parameter`, `rename_parameter`, which
  conditions and blend spaces follow, `remove_parameter`); layers
  (`add_layer`, `set_layer`, `set_layer_mask`, `remove_layer`); states
  (`set_state`, `rename_state`, `set_initial_state`,
  `set_graph_node_position`, `remove_state`); transitions
  (`add_transition`, `set_transition` by index, `move_transition` with `index`
  and `to_index`, `remove_transition`).

#### Animation workspace

Choose a model and open **Skeleton** next to Dopesheet and Curves. Select a
named transform in the hierarchy, plot or directly on the preview model.
The colored handles in the 3D viewport operate on the selected joint.
Move along an axis or plane, drag a rotation ring or scale a local axis.
Choose a constraint to drag its target instead. The line between the
end effector and its IK goal turns red when they differ by more than
0.01 world units. Cancel a drag to discard the draft. Drag in Front, Side or Top view to
key the current tool at the playhead. Releasing a drag records one undo step.
The plot shows the bind pose in grey. **Path** samples the selected trajectory.
Matrix-only nodes are read-only. A single-transform model has no IK chain.

For a planted hand, select the hand, key a **Two bone** point in model space,
then edit **Pole** to choose the bend. Change Influence to release the hand.
FABRIK uses a configurable chain length. A parent constraint accepts a joint
name and a source-local offset. Remove a channel before replacing its solver.
Open **Joint mask** on a graph to set influence on a joint or its whole branch.
**Paint joint weights** uses a soft brush in the joint plot. Set weight
(0–100%) and radius (pixels), then drag over joints. A stroke is one undo
step. This edits animation layer influence, not vertex skin weights.

Poses saved by name are local to the project in `.garnet/poses.json`. On
another model, select a destination joint in the preview and click a source
row in Pose library, or enter `source=target` pairs. Set the
translation scale before applying the pose. Importing a take and baking
constraints replace joint tracks in the active clip. Both actions are undoable
and leave the source model untouched.

The preview and scene animator share `RigPlayback`. A host can supply assets
with `AnimationLibrary#register_rig`. With the glTF loader linked, project
assets load on first use. Their external resources must be inside the project.
Pre-register rigs in packaged builds without source model files.

**Curves** can compare another clip, match loop endpoints, and smooth,
simplify or perturb a contiguous key selection. The sprite inspector compares
direction rows and edits rectangular or elliptical damage, interaction and
vulnerability regions. Transitions expose priority, shared synchronization
markers and the switch point for held values and sprite frames.

Use `rebind_target` with `from` and `to` scene IDs without the leading
at-sign to repair every matching track, driver input and destination in a
clip. The inspector suggests nodes with compatible component types and
commits the selected repair as one undo step.

#### Domain error codes

Errors keep one of the stable `SceneData::Error::CODES` (`invalid_value`,
`revision_conflict`, …) as `code`, so tools that know only those still
branch correctly. A document kind can add its own, more specific code:
`domain` names the kind and `domain_code` is the kind's code, such as a
graph's `type_mismatch` or `cycle`. The CLI's JSON errors (`garnet asset`
and `garnet scene`, on standard error) and MCP failures include both:

```json
{"code": "invalid_value", "domain": "graph", "domain_code": "type_mismatch",
 "message": "Cannot connect color to float", "path": "edges.3"}
```

A `DocumentType` lists its codes in `error_codes` (code to meaning), and
`garnet asset schema KIND --errors` or MCP `get_document_schema` with
`errors: true` prints them beside the stable ones. Domain codes are
lowercase words joined by underscores and never repeat a stable code.
`Error.domain` turns another shard's error into one: a stable code stays
the `code`, anything else becomes the `domain_code`, with the stable code
`codes:` maps it to (or `fallback:`, `invalid` by default) as `code`:

```crystal
rescue error : Garnet::UIGraph::Error
  raise Garnet::SceneData::Error.domain("material_graph", error.code, error.message || "",
    path: error.path, codes: {"type_mismatch" => "invalid_value", "cycle" => "invalid_value"})
```

#### Wave-1 documents as asset kinds

The editing shards built for the modes (`ui-graph`, `ui-timeline`, `raster`,
`audio-edit`, `mesh-edit`) don't depend on `scene-data`. Their documents
have the `AssetDocument` shape, so the mode that owns an asset kind wraps
one in a thin adapter. None is registered here: choosing the kind name,
extension and importer, and saving side files, are the owning mode's
decisions (Paint for `raster`, Sound Lab for `audio-edit`, Modeling for
`mesh-edit`; a `UIGraph::Graph` is a library each graph mode embeds). The
recipe:

1. Subclass `AssetDocument` and forward `revision`, `tree`, `apply_json`,
   `validate`, `undo`, `redo`, `can_undo?`, `can_redo?` and `metadata` to
   the wrapped document. Return the mode's kind from `kind`.
2. Translate the shard's error into `SceneData::Error.domain(kind, …)` in
   each forwarded call. `Raster::Error` and `UIGraph::Error` codes such as
   `revision_conflict` or `out_of_range` are stable codes already; others
   (`layer_locked`, `cycle`, `non_manifold`) become domain codes.
3. Subclass `DocumentType`: `open` parses with the shard (`Raster::Document.load`,
   `AudioEdit::EditDocument`, `MeshEdit::Document`), `document_schema` and
   `operations_schema` return the shard's schemas (`Raster::Schema.operations`,
   `EditDocument.operations_schema`, `MeshEdit::Document.operations_schema`),
   and `error_codes` lists the shard's codes that aren't stable ones.
4. Register it from a `DocumentPlugin` in the mode's shard.

Heavy-data documents keep their payloads in side files (see below).

#### Side files

A kind whose documents carry heavy binary payloads (pixels, samples,
meshes) keeps them in side files beside the JSON rather than in the tree.
The `DocumentType` declares their patterns and the document hands over and
takes back the bytes, keyed by each file's suffix:

```crystal
class PaintDocumentType < Garnet::SceneData::DocumentType
  def side_files : Array(String)
    [".pixels.bin"] # hero.paint.json.pixels.bin
  end
end

class PaintDocument < Garnet::SceneData::AssetDocument
  def side_files : Hash(String, Bytes)
    {".pixels.bin" => @pixels}
  end

  def load_side_files(files : Hash(String, Bytes)) : Nil
    @pixels = files[".pixels.bin"]? || Bytes.new(0)
  end
end
```

A pattern (`SceneData::SideFile::Pattern`) is a suffix appended to the main
file's path. Its last segment may use `*` for one file name, so
`".takes/*.flac"` names every FLAC file in `voice.audio.json.takes/`, and
the document's keys are then `".takes/intro.flac"` and so on. Other shards
add patterns to a kind they don't own, such as a mode that keeps a
heavy-data format of its own beside another shard's documents:

```crystal
documents.register_side_files("terrain", [".erosion/*.bin"]) # in a DocumentPlugin
documents.side_files("terrain") # the type's patterns, then registered ones
```

`AssetFile` loads them when the document opens and writes them when it
saves, in one `FileCommit` with the main file: side files first, the main
file last. Each side file starts with a one-line stamp holding the SHA-256
of the main file it was saved with (`SceneData::SideFile`), so a side file
left by an interrupted save or edited outside the editor fails to open
with `revision_conflict` instead of pairing the JSON with the wrong
payload. A side file on disk the document no longer lists is removed on
save, along with a side-file folder that leaves empty, and a key no pattern
names is refused. Edits that change a payload must advance the document's
`revision`; the editor compares payload digests to tell whether it is
unsaved. The editor's asset database ignores side files
(`DocumentRegistry#side_file?`, through `Content::AssetDatabase#ignore`), so
an importer of their extension never claims them. Importers that read side
files strip the stamp with `SceneData::SideFile.read`.

#### Saving several files

`ProjectSession#save_all`, `#save_transaction` and `garnet asset apply
--batch` save their documents as one `Editor::FileCommit`
(`Editor.save_files`). Every file is written to a temporary file beside its
target first, so a failure while writing (a full disk, a document that
cannot serialize, a file changed on disk since it was opened) changes
nothing. Then each target is renamed into place, keeping the previous
version as a backup until all of them are; if a rename fails, the files
already replaced are restored from their backups and the error is raised.

That is as atomic as the filesystem allows, not fully atomic. Each file is
replaced in one rename, so nobody reads a half-written file, but the set
of files changes one rename at a time: another process can see some new
and some old during the commit, and a crash or power loss in the middle
leaves them mixed, with `.garnet-*.bak` backups beside them. Side-file
stamps exist to catch exactly that for a single document.

### Multi-document transactions

Renames and reference fix-ups touch several documents at once: an item
renamed in a data table, the tables and scenes that name it. A transaction
applies one batch of operations to each document as a single step:

```crystal
parts = [
  Garnet::Editor::TransactionPart.new("items", [rename_row], revision: 4_u64),
  Garnet::Editor::TransactionPart.new("shops", [set_item]),
  Garnet::Editor::TransactionPart.new("market", [rename_node]), # a scene
]
transaction = session.transact("Rename potion to tonic", parts)
session.transactions.undo # reverts all three
session.transactions.redo
```

- **All or nothing.** `ProjectSession#transact` opens what it needs, checks
  every `revision` guard, then runs every batch on a scratch copy, and only
  then applies them. A failing part changes nothing; its error keeps its
  `code` and puts the document first in its `path` (`shops:rows.morning`).
  A document named twice is a `duplicate`. `#check_transaction` returns the
  resulting trees without applying anything.
- **One undo step.** Each document's history gets its part as usual, and
  `session.transactions` (a `TransactionHistory`) records one step that
  undoes and redoes the parts together, last document first.
- **Revision guards on undo.** The step stays whole while every document is
  the same open object with the contents the transaction left it at. An
  outside change that was itself reverted (an edit and then the document's
  own Undo) doesn't count, even though the revision moved on: undo and redo
  then check that each document lands on the tree its part recorded, and
  put the document back and refuse when its own history held another edit
  on top (say, an edit reverted by hand, or an edit that dropped the
  document's own redo). Once a document's contents differ, or it is closed
  or reloaded, undoing the whole step fails with `revision_conflict` naming
  that document and the step is dropped; each part can still be undone in
  its own document. Reloading after an import clears the history.

**Binding widgets to documents.** `Editor::DocumentTarget(T)` is a
`UI::Target` for a value inside an open asset document, so an inspector
widget in the editor's UI World edits a document whose effect shows in
another World (Preview, the material library, a sandbox stage):

```crystal
cutoff = Garnet::Editor::DocumentTarget.data_number(session, "mat.crate", "cutoff",
  gesture: -> { slider[UI::Interactive].state.pressed? })
slider << UI::Bind.value(UI::Amount, cutoff)
```

Reading follows the document's revision (and which document object is
open), so an unchanged document costs one comparison per frame. Writing
always goes through `ProjectSession#transact`, never the document directly:
the edit is validated and recorded like any other, and an undo, a redo or
an agent's edit shows in the widget on the next sync. With `gesture:`, the
writes made while it holds (a drag) collapse into one undo step.
`data_number`, `data_flag` and `data_field` cover data and material fields
(`row:` for tables, `fallback:` for an unset field); `DocumentTarget.path`
reads any JSON path and takes the kind's operations for writes. The
Materials inspector binds its sliders and checkboxes this way.
`DocumentsTarget(T)` binds one value across several documents (one import
setting of every selected asset): it reads the first, `#mixed?` says
whether they differ, and a write is one transaction over all of them.

**Undo routing in the editor.** A mode says which document its Undo acts on
with `EditorMode#history_document` (Data and Materials return the open
asset; modes that leave Undo to the editor act on the open scene). When the
newest transaction includes that document and is still whole, Undo and
Redo revert or reapply the entire transaction; otherwise they act on the
one document, as before. The commands `transaction.undo` and
`transaction.redo` (Edit category) step the newest transaction from any
mode. `Workspace#transact` applies one and refreshes the panels.

From the CLI, `garnet asset apply --batch FILE [--dry-run]` applies a
transaction file and saves the documents together (see
[Saving several files](#saving-several-files)):

```json
{"label": "Rename potion", "documents": [
  {"document": "items", "operations": [{"op": "rename_row", "row": "potion", "id": "tonic"}], "revision": 4},
  {"document": "market", "operations": [{"op": "rename", "node": "stall", "name": "Tonic stall"}]}]}
```

### Profiling sessions

The Profiler mode shows the Preview's frame dump and ECS system timings.
Its charts use `garnet-ui-charts`. Hover a frame to inspect a sample, or
sort the event table by a column to find expensive spans.
For representative numbers, profile a player build instead: `garnet run
--profiling` records a `.gprof` session (see the garnet-runtime README) to
`.garnet/profiles/`. **Open Profile Session…** (`profiler.open_session`,
also a button in the Profiler) lists the project's session files (the
project root, `.garnet/profiles/` and `.garnet/build/*/`), and **Open Latest
Profile Session** opens the newest. With a session open the Profiler shows:

- the session's frames, duration, average fps, frame-time percentiles,
  draws, triangles, GPU time and GC summary;
- a timeline of one frame (the slowest, or a hitch you click): a lane per
  thread (the World thread and each Jobs worker) with every system and
  `Profile.measure` span placed at its start, a GC lane, the frame's
  markers and its render passes with CPU and GPU times. Pipelined
  renderers submit a frame later on their own thread, so passes are listed
  rather than placed. **Slowest Frame** goes back;
- a frame-time histogram, the slowest hitches with their GC pauses and
  markers, and per-pass CPU/GPU statistics;
- per-system and per-phase statistics, jobs, markers and counters.

Open **Audio** in the Profiler detail pane with the tab or the
`profiler.tab_audio` command to inspect a recorded game's mixer.
Select a frame for exact readings or drag across the frame strip to compare
trends. Click a peak frame number to jump there. **Full session**
clears the selection. The audio scope follows game frames across all threads.

When the recording contains individual voice observations, open **Voices**.
Filter by emitter, cue, mixer, voice, entity identity or latest state. A cue
can be queued and skipped without ever receiving a mixer voice. **Inspect**
shows the observations in recording order, including multiple events in
one frame. Click a frame number to narrow the timeline, **Full session**
to follow the cue across the capture, or **Voices** to return to the list.
**Mixer** returns to the counters.

A dash means the observation has no reading for that field. Linear gain
and pan are voice controls, so zero gain alone does not imply virtualization.
Frame numbers refer to observations on the game thread. The first and last
observations can be clipped by the selected range or recording window.
The emitter's world, slot and generation identify an entity in the recorded
game. A matching slot in the open editor scene can be a different entity.

Render load compares mixer elapsed time with the duration of audio produced.
At 100% they are equal. Check underrun frames for actual gaps at the device.
Decoder time is included in render time. PCM memory covers distinct active
clip data and stream buffers. Peaks in the bus meters are shown in dBFS.
A sample count replaces the trend when readings are missing.

MCP `get_profile_summary` includes an `audio` object keyed by measurement,
with units, sample counts, averages, peaks and peak frames. Only counters
that accumulate work or events have totals. `get_profile_timeline` returns
raw frame values, including linear bus peaks (1.0 is full scale). Both omit
missing measurements and omit `audio` entirely when no samples are available.
Frames with voice observations also include `audio_voices` in
`get_profile_timeline`. Link events by `cue` when present, otherwise use
the pair `mixer` and `voice`. The optional `emitter` is the recorded name.
64-bit identifiers are decimal strings to preserve precision.

Sessions recorded on phones stay on the device. **Pull Profile Sessions
from Device** (`profiler.pull_from_device`, also a button in the Profiler)
copies them into `.garnet/profiles/` in a background job, as `garnet profile
pull` does (adb for Android, devicectl for iPhones and iPads, simctl for a
booted simulator; see the garnet-cli README), then opens the newest.

**Close Profile Session** returns to the Preview. The editor only reads the
file: games never talk to the editor. `Workspace#open_profile_session`,
`#profile_session_files`, `#profile_summary_json`, `#profile_timeline_json`,
`#profile_span_source_json` and `#pull_profile_sessions` expose these features to plugins.

#### From a profiler span to source

Select a timeline span or GPU pass in an open recording and attach
**Selection** in the Agent sidebar. The snapshot includes the measured
sample, recording percentiles, available stacks and allocations, and
current source excerpts. The read-only MCP tool `get_profile_span_source`
with no arguments reads that selection while the Profiler is visible.
To look up another sample in the open recording or live Preview, use its
exact name from `get_profile_timeline`, for example
`{"name":"render.2d","frame":2,"lane_id":"128"}`. Without a frame the
tool picks the slowest frame containing the name. For repeated names give
the CPU lane and `start_ms`, or `lane_id: "gpu"` and the zero-based
`pass_index`. The query never opens a path supplied by the caller.

Workshop parses Crystal syntax on demand. It matches scheduled systems,
`Profile.measure`, `Profile.mark`, editor host timers and renderer scopes,
including dynamically prefixed labels. It checks recorded stack lines
against current instrumentation. File and line numbers refer to project
sources (including open drafts) or the local Garnet checkout. With the
sidebar open, selecting a span starts a background scan of engine sources.
Workshop refreshes the engine index when the recording changes and reads
project files at lookup time. No project code or macros run during lookup
and older recordings need no conversion.

`source.matches` identifies timing sites. `implementations` and `related`
show possible paths through the code. Look at `status` and `match_count`
before inferring which path ran. A missing checkout, generated code or an
unfinished edit can leave a label unresolved. The source may have changed
since recording. `recording_ms` summarizes individual samples of that
timer. `timing` describes enclosing and contained intervals on the same
lane where available. These intervals alone cannot prove a call graph.
For CPU render bars, offsets are synthetic and `timing.pass` reports the
paired submission and GPU work. CPU scopes can include nested submissions.

### Build profiles and releases

`Editor::Releases` (`Context#releases`, one per project session) is the
editor side of the CLI's saved build profiles
(`release/profiles/<id>.profile.json`, see the garnet-cli README). The
editor and MCP tools use this service. The Workshop example includes a
desktop profile at `examples/workspace/release/profiles/desktop.profile.json`.

- **Documents.** `ProjectSession#build_profile(reference)` opens a profile
  as a `BuildProfileDocument` (kind `build_profile`) with `set {path,
  value}`, `unset {path}` and `replace {profile}` operations. They are
  validated by the CLI's own parser, so `Editor::DocumentTarget`,
  `ProjectSession#transact` and undo work on profiles like any document.
  Problems that only build profiles have carry `domain: "build_profile"`
  and a `domain_code` (`unknown_target`, `invalid_backend`,
  `unsupported_version`).
- **Builds and runs are the CLI.** `build(id, validate:, profiling:)`,
  `run(build)`, `run_with_profiling(id)` and `check(id)` run `garnet build
  --profile`, `garnet run --build`, `garnet run --profile --profiling` and
  `garnet release check` as child processes on `Context#jobs`, so a profile
  builds the same way from the editor, the command line and CI. A build
  saves the profile's unsaved edits first. Each job shows the build log's
  last line as progress, and cancelling it stops the process and records
  the build as cancelled.
- **Processes live on the editor thread.** Job threads can't wait for a
  child process without `-Dpreview_mt`, so `Releases#poll` (called every
  frame by the workspace) starts and reaps the `garnet` processes and the
  jobs only watch them. Headless tools and specs call `Releases#wait`.
- **History.** `history(id?)`, `report?(build)`, `log(build)`,
  `run_log(build)` and `forget(build)` read `.garnet/release/builds/`.

`Workbench#open_source(path, line)` opens a compiler problem's file and line
in the Code mode, and `Workbench#show_profile_session(path)` opens a
recorded session in the Profiler; `Context` forwards both to modes.

At run time, `LoaderPlugin.startup_scene` picks the plugin's scene, else
`GARNET_SCENE`, else the scene a profile compiled in (`GARNET_BUILD_SCENE`).
`LoaderPlugin.resolve_project_dir` also finds the `garnet.project.json`
beside the executable of a Windows or Linux package.

### Agents (MCP)

A running editor hosts a [Model Context Protocol](https://modelcontextprotocol.io)
server. Call `get_mode_context` to answer questions about “this selection”.
Omit `mode` for the visible tab, or pass a mode ID from `get_state` to inspect
a background tab. The response includes the tab's attachment kinds, document
or file identity where applicable, and its own selection. The top-level
`get_state.selection` continues to describe scene entities.

The `selection` field is null when nothing can be captured. Otherwise it
contains a display name, a navigation target when available, and the same
text that **Attach Selection** would send. Above 64 KiB, `truncated` is true
and the text is omitted. Read the document by ID for the full draft.
Ranges in Code and shader source use UTF-8 byte offsets with an exclusive
end. Reuse the returned target to restore the range. If the selected bytes
have changed, navigation fails.

Use `list_commands` with the same mode to find enabled actions. For example,
inspect `{"mode":"materials"}`, then pass `{"id":"materials.show_generated"}`
to `run_command` to toggle generated shader code. Commands scoped to a tab
can run in the background. Pass `mode` for workspace-wide actions such as
undo. Use `workspace.mode.ui` to switch tabs or pass a target such as
`garnet://ui/hud/play` to `reveal_reference` to also select a widget.

Mode plugins provide lightweight metadata with `EditorMode#mode_state`,
selection snapshots with `attachment_sources`, and navigation with
`reveal_reference`. Override `attachment_variant` when the available actions
can change within a tab.

| Tool | What it does |
| --- | --- |
| `list_commands`, `run_command` | The command palette: save, build, play, toggle tools, in any mode |
| `get_state` | Project, modes, scene revision and selection, undo/redo, and visible tab metadata in `active_context` |
| `get_mode_context` | Inspect the current selection in Scenes, Assets, Animation, Code, Profiler, UI Builder, Materials & Shaders, or Sound |
| `reveal_reference` | Open a verified Workshop target and return the new tab context |
| `get_scene`, `apply_operations` | Read the open scene and apply [operations](#edit-operations-and-undo) as one undoable edit, optionally only at a given revision |
| `select` | Select nodes by id |
| `control_animation` | Open an animation by `reference`, choose `sub_view`, scrub with `time`, set `playing`, or drive graph `parameters`. Returns active state, playback time, normalized state time, transition audition, binding issues and event count. |
| `set_sound_solos` | [Solo signal paths](SOUND.md#solo-a-signal-path) on the open mixer `document`. Pass `buses` as unique bus names or an empty list to clear. Returns the solo selection and routing roles. |
| `preview_sound_blend` | Audition a [snapshot blend](SOUND.md#save-a-snapshot-blend) on the open mixer `document`. Pass `weights` keyed by snapshot name, each between 0 and 1 with a positive total. Returns weights, normalized shares and target controls. Use `capture_blend` through `apply_document_operations` to save. |
| `set_sound_patch_view` | Select a [Sound patch passage](SOUND.md#zoom-the-patch-timeline) on the open `document` with `first` inclusive and `limit` exclusive in 48 kHz frames. Returns `first`, inclusive `last` and `total`. Requires Sound. |
| `set_sound_patch_grid` | Set the [Sound patch grid](SOUND.md#align-patch-events-and-loops-to-a-beat) on the open `document` with `bpm` (30–300) and `division` (0 for Free or 1–4 per beat). Leaves existing events and the passage unchanged. |
| `select_sound_patch_probe` | Pin [Scope](SOUND.md#inspect-a-node-with-scope) to an active node in the open `document`. Pass an `id` and optional `port` from `audition.patch_graph.scope_ports`, including signals inside subpatches. Returns the scope state and leaves the canvas selection alone. Use `sound.patch_scope_spectrum` during playback to [inspect frequencies](SOUND.md#inspect-frequencies-at-a-patch-node). |
| `select_sound_patch_lane` | Open a [Sound patch track](SOUND.md#compare-patch-tracks) using the current `document` and an `id` from `audition.patch_graph.lanes`. Returns the view and selected parameter or trigger. |
| `edit_sound_patch_events` | [Edit the selected passage](SOUND.md#edit-passage-events-on-selected-lanes) in the current `document`. Set `action` to `copy` or `move` with a `destination` frame, `quantize` with the current grid, or `clear`. Optional `lanes` overrides `audition.patch_view.event_lanes` for one call. Returns the resulting patch view. |
| `get_schema` | JSON Schema of the project's scenes, of operations, of one data schema's assets or of data operations |
| `get_overrides`, `apply_to_source` | A placed instance's overrides and the operations applying them would make; apply them to the source scene and inherit them back |
| `create_variant` | Create a variant scene asset of a base scene, optionally starting from a placement's overrides |
| `data_schemas`, `get_data`, `create_data` | The project's data schemas; read or create a [data asset](#data-assets-and-tables) |
| `apply_operations` with `document` | Apply operations to any registered editable asset document (data, material, or plugin kinds) as one undoable edit |
| `list_documents`, `get_document`, `create_document` | List, read or create any registered editable [asset document](#editable-asset-documents) |
| `apply_document_operations`, `undo_document`, `redo_document`, `save_document`, `get_document_schema` | Apply revision-checked operations, undo/redo, save or fetch the JSON Schema of any registered document kind |
| `apply_transaction`, `undo_transaction`, `redo_transaction`, `list_transactions` | Apply operations to several scenes and documents as one all-or-nothing [transaction](#multi-document-transactions) (optionally `dry_run`), and step or list transactions |
| `find_assets`, `get_asset` | Search the asset library (`kind:texture in:ui -is:used`) and describe an asset: settings, sidecar document, import status, uses and used-by |
| `plan_asset_operations`, `apply_asset_operations`, `undo_asset_operations`, `redo_asset_operations`, `list_trashed_assets` | [Asset library](#asset-library-services) changes: settings, presets, labels, moves and renames of assets and folders that keep references, adding files, trash and restore, reimport |
| `validate_assets`, `get_asset_library` | Problems the [validators](#asset-library-services) find, with quick fixes, and the project's import presets and collections |
| `list_jobs`, `get_job`, `cancel_job` | Follow and cancel [background jobs](#background-jobs) |
| `import_csv`, `export_csv` | Merge CSV (a project path or text) into a data table, or export one |
| `start_preview`, `stop_preview`, `get_preview`, `set_system`, `keep_runtime_values` | The scene running in Preview: its systems and entities, switching systems, keeping runtime values |
| `get_frame_dump` | Latest per-pass render dump (target sizes, draws, instances, triangles, CPU/GPU timings), Shader Complexity draw rankings, Preview ECS systems and editor traces |
| `list_profile_sessions`, `open_profile_session`, `get_profile_summary` | [Profiling sessions](#profiling-sessions) recorded by player builds: list the project's `.gprof` files, open one in the Profiler, and get its statistics (frame times, hitches, systems, passes, GC, markers, counters), optionally for a frame range |
| `get_profile_frames`, `get_profile_call_tree`, `get_profile_gpu` | Inspect frame ranges, call trees and GPU passes |
| `find_hitches`, `get_frame_capture`, `compare_profile_sessions` | Investigate long frames and compare recorded workloads |
| `export_profile_trace`, `record_player_profile` | Export traces and start player captures |
| `get_profile_timeline` | One frame of a session (default: the slowest) laid out in time: lanes per thread with each span's start and duration, GC, markers and passes |
| `get_profile_span_source` | [Trace a selection or recorded name to source](#from-a-profiler-span-to-source) with measured timing, possible implementations and source locations |
| `pull_profile_sessions` | Copy sessions off an Android device, iPhone/iPad or booted simulator into `.garnet/profiles/` and open the newest (answers when the job finishes) |
| `list_build_profiles`, `create_build_profile`, `check_build_profile`, `build_profile`, `run_build`, `run_build_with_profiling`, `cancel_build`, `list_builds`, `get_build` | [Build profiles and releases](#build-profiles-and-releases): saved profiles (edit them with `get_document` / `apply_document_operations`, kind `build_profile`), prerequisite checks with fix-it hints, builds as jobs, the build history and reports |
| `get_logs` | Console entries after a sequence number |
| `get_ui`, `screenshot` | The UI's accessibility tree and a PNG of the window |

Failures carry the structured scene error (`code`, `path`, `expected`,
`actual`, and a kind's own `domain` and `domain_code` when it has one). Agent edits land in the same history as the user's, so
`workspace.undo` reverts them.

Agents don't move the user around. `run_command` runs a command from any
mode without switching the visible one: a mode's command acts in its mode,
and a workspace-wide one acts in the `mode` argument if given (so
`workspace.undo` with `"code"` undoes in the open file). A switch the command
would make becomes a dot on that mode's tab instead. Only the
`workspace.mode.*` commands switch on purpose.

What changed is highlighted by the UI's
[attention](../ui/README.md#attention-and-value-bindings), and it doesn't
matter who changed it: an agent, game code in Preview, undo, or another
panel. Hierarchy rows, inspector headings, components, fields and tool
buttons carry element ids and fingerprints. Any of them that changed since
the user last saw it glows when it is next shown, for example when the
edited entity is selected. Until then, the tabs of its panel and mode show
a dot. The ids follow `Workspace.node_element`, `field_element` and the
other `*_element` methods.

The server speaks Streamable HTTP (JSON responses) at `POST /mcp` on
`127.0.0.1`, port 7341 or a free one if that's taken
(`GARNET_EDITOR_MCP_PORT` picks another). Every request needs
`Authorization: Bearer TOKEN`; browser requests from non-local origins are
refused. The token lives in the project's `.garnet/mcp-token`, and while the
editor runs `.garnet/mcp.json` holds `{"url", "token", "pid"}` (both files
are readable only by you). `GARNET_EDITOR_MCP=0` turns the server off.
Requests are queued and run on the editor thread between frames.

## Property editor example

`Document#edit` stages property writes, component additions, node creation,
removal and reparenting. It validates the whole candidate before publishing
the document and patching the attached preview (or publishing a rebuilt one).
Failed validation preserves the previous version.

```sh
scripts/check-composition example-editor
"${TMPDIR:-/tmp}/garnet-editor"
```

The example registers a marker factory and two number fields on the real
scene transform component. Select a node in the hierarchy, edit its fields,
and apply the changes to the live World preview. Add, move and delete nodes
in the same scene document. Pass a scene JSON input path and a separate output
path as positional arguments to show a Save button.

## Testing the editor

Opening a scene leaves the code linter idle. Opening Code or running
`code.run_lint` starts the project lint pass.

Run `crystal spec -Dpreview_mt -Dexecution_context` and then
`crystal spec -Dpreview_mt -Dexecution_context examples/workspace` from
this shard with its dependencies on `CRYSTAL_PATH`. The second suite
registers fixture plugins and runs in its own process.

The component reload and live preview specs run the CLI's Crystal interpreter
helpers in child processes. Use a Garnet checkout with sibling CLI, math,
color, reflect, jobs, ECS, input and scene shards. The helpers are compiled
without the multithreading flags and need LLVM development libraries. Set
`LLVM_CONFIG` if needed, or point `GARNET_COMPONENT_LOADER` and
`GARNET_PREVIEW_RUNNER` at prebuilt helpers. The editor rebuilds cached helpers
when their entry point or shared `cli/src/worker_output.cr` changes. CI builds
both from the same sources installed by Shards. Each child keeps its pipes on
one fiber while a standby moves from the background loader to the editor.
The worker must send a `ready` event before it can be used.

### Animation authoring and playback

- In the clip inspector use **Add sheet** to pick a texture. Set columns
  and rows and choose **Slice** to replace the sequence at the clip FPS.
  Choose a facing, row and mirror flag. Select a frame on the dope sheet
  to edit its column, exposure in seconds, pivot, anchors and hitboxes.
  Coordinates are fractions of the cell, measured from its top left before
  reflection. **Onion skin** compares neighbouring cells at the same pivot.
  The `set_sprite` operation accepts a sprite sequence or null to remove it.
- **Add driver** creates a numeric track with a `$` prefix. Use **Drive**
  to link it to properties. Vector sources can drive a scalar from one
  channel. A response curve runs before scale, offset and optional limits.
  The preview range is local to the editor. Select multiple keys to
  stretch timing around the earliest one, or select a curve key to set
  individual slopes and weights. **Normalize** and **Ghost** change the view.
- Event markers accept a receiver label, optional JSON data and duration.
  The sandbox logs cues without running gameplay handlers. Read
  `Animator#recent_events` for the receiver, phase and data in a game.
- Graph states support entry and exit cues. Float parameters can smooth
  over a half-life in seconds and wrap at a period such as 360 degrees.
  **Edit blend space** opens the sample plot. Drag an existing point to
  reposition it or empty space to test inputs. Snap uses tenths of each
  displayed axis. **Arrange** places reachable states by distance from Entry.
- Select a transition to set destination offset, phase synchronization,
  easing and interruption. Pause after playback to review up to 180
  evaluated poses and the decisions made on each update. **Live** returns
  to the latest pose. Review does not re-dispatch events. MCP
  `control_animation` accepts `direction` and `trace_frame` (zero-based,
  or -1 for live) and returns the sampled motions and decisions.
- In a game call `animator.face("left")` for directional sprites,
  `animator.override_motions({"walk" => "walk_heavy"})` to remap clips
  per actor, and `animator.record(120)` for opt-in evaluator history.

### Diagnosing animation playback

A weighted numeric layer starts from the target's original values. Missing
tracks fade back to the underlying layer or original value. Inspect
`animator.state.diagnostics` for unresolved targets and rejected writes.

Set **Sync marker** to a shared clip marker to align contacts during fades.
Pause and select **Prev** in Playback history to see recorded inputs, clocks,
events and graph update cost. **Live** returns to the current evaluator.
On sprite sheets, drag the pivot, anchors or opposite box corners. A drag
commits one undoable frame edit on release, including in mirrored directions.

Register event handlers on the same registry used by AnimatorPlugin.
For example, `registry.on_animation_cue("audio", "footstep", Int32) { |entity, event, surface| play_step(entity, surface) }`
accepts an integer JSON payload. The event inspector lists registered names
and validates data without running handlers. Only ECS playback dispatches
events. Unaddressed events remain available via `recent_events`.

In Scenes Preview, select an animated node in Runtime and choose **Trace animation**
to retain the last 120 graph updates. **Stop trace** releases those frames.
Agents can use `control_animation` with `preview_node` and optional
`trace_capacity` (0–600) or a zero-based `trace_frame`. This reads the running
entity without seeking it or changing the sandbox. Frame indices count from
the oldest retained update. Pause Preview before comparing indices.

For clips with more than eight drivers or links, use the search field
and page controls in each section. While dragging the ruler, the stage
updates continuously. Editable inspector values refresh on release.

### Finding and repairing animation dependencies

Choose **Project dependencies** in the Animation inspector. **Used by**
includes asset database references and controllers, nested machines and
animation sets. Click a linked clip or controller to open it. **Compare
with clip** shows the current value in red and the candidate in green.
It compares keys at their authored times, including interpolation and
tangents, sprite frames and attachments, event payloads, markers, drivers,
frame rate, duration and looping. Click a key to scrub to its time and
frame it if present. **Overlay curves** draws the candidate as a ghost.
Use **Ghost** to clear the overlay. Comparisons use open drafts first.
Run the comparison again to refresh a snapshot after editing.

**Rebind across clips** groups absolute scene IDs across the project,
including formula inputs and sprite props. Choose the old ID, search the
active scene for a replacement and review every affected clip. The editor
validates required component types and checks document revisions before
applying a single undoable transaction. The list spans scenes, so check
for reused IDs. **Save repaired clips** saves all changes in those files
together, including any earlier unsaved edits in those files. Nothing
is written by the review or Apply steps.

### Tracing a live property

Start Scenes Preview and click **Trace** beside a readable inspector
field. Runtime shows its latest value and the last three changes. MCP
`get_preview` includes `property_trace` with up to 64 serialized changes.
Use **Stop tracing** to detach. Tracing keeps parallel scheduling enabled.
The probe records changes through World and Mut writes, including values
that are restored within one system. Click **write** to open a direct
write site or **registration** to open the system declaration when only
that location is available. The MCP changes carry the same file, line
and origin when available. A graph entry identifies the active mix. A
clip entry can name a driver and its inputs. Identical writes are omitted.
Uninstrumented in-place edits are sampled at serial system or parallel
group boundaries and can be missed if they cancel within that interval.

### Retarget a clip

Choose a source model and open **Skeleton → Retarget motion → Compare
model**. The two previews share the playhead. Auto matching prefers exact
names, then unambiguous normalized names, accounting for namespaces,
punctuation and side markers like LeftHand and Hand.L. Check the mapped
count and edit target names to handle exceptions. Leave a target blank to
omit it. The same matching tool is available in the pose library.

Adjust **Scale** for translation and **Mirror** for reflection across X.
Mirroring keeps the joint mapping. Swap the left and right targets in
the map when appropriate. Name the profile and press Enter, then choose
**Save profile**. Reopen the same source model to load it. The editor
checks stale joint names and duplicate destinations. **Bake mapped joints
to new clip** samples bind-relative motion at the clip frame rate and
opens an independent clip. It preserves unrelated properties and events. Save open edits before importing the new clip.
Unlink driven rig channels first. To limit memory, the editor accepts
up to 500,000 destination joint samples per bake.

### Customize the animation workspace

Open **Setup** beside Search. Name and save the current dock arrangement,
load a saved layout, or restore the default. The current arrangement also
participates in Workshop layout autosave. Layout presets and retarget
profiles live in the project editor settings. Keyboard overrides live in
the user keymap. Enter a shortcut such as `Shift+K`, with commas between
alternatives. Clear the field to unbind or use **Reset** to restore the
default. Conflicts leave the existing bindings unchanged.

Space toggles playback, comma and period step frames, Home and End jump
to clip boundaries, Shift+R toggles Auto-Key and Shift+K keys the pose.
Right-click a library asset to open it or inspect dependencies. Right-click
a different clip to compare. Right-click a key in either the dopesheet or
curve view to frame, interpolate or remove the selection. Right-clicking
within the current group keeps it selected. Dragging one key in time moves
all components of its property together. A collision leaves both keys
intact and shows a dismissible error.

### Animation authoring workflows

* Open **+ Track** and choose the subject or search for an entity in the
  current scene. A scene target uses `@scene-id/component.property`. Changing
  its display name or parent preserves the binding. Changing its ID requires
  rebinding. Legacy suffixes must be unambiguous. Preview builds separate
  entities for the referenced components and reports missing targets.
* A link can use `v` and named inputs such as `wind=$gust`. The evaluator
  checks types and dependency cycles before applying a change. Arithmetic is
  also accepted in the inspector's numeric input boxes.
* In the dopesheet, filter tracks or focus and pin tracks from a selection.
  **All** clears the filters. The selection inspector can reverse or distribute
  key times and transform values. In **Clip**, enter positive seconds to
  insert time at the playhead or negative seconds to cut, including cues and
  markers. Sprite timing is edited with the frame exposures.
* On a sprite frame, add a named anchor. Choose **Choose scene prop**,
  select a node and click **Bind to** beside its anchor name. A prop
  uses `@scene-id` and follows the camera-facing sprite, even with
  different parents. For gameplay rigs, type a plain endpoint such as
  `rope` instead and sample it with `SpritePose#attachment`. The ring
  shows bound points. Missing frames release the target and show a gap.
  The animator uses the first 3D camera in the world for billboards,
  while the sandbox uses its orbit camera.
* For a packed texture, **Slice transparent gutters** replaces the sequence
  from the decoded image, preserving the source texture. Use undo to restore
  the old frames. Use grid slicing if frames touch. Set onion depth and opacity
  or use 1:1 scaling. Copy pivots, anchors or hitboxes across frames without
  changing individual durations.
* Select a controller state to create or reuse a subgraph. Open it by
  double-clicking the state and use the parent button to return. History
  resumes the last leaf on re-entry. Editing a shared machine affects every
  referencing state. The layer overview lists animation sets. Pick overrides
  per slot and select the same set on the Animator component for runtime use.
  The underlying document operations are set_machine, remove_machine,
  set_animation_set and remove_animation_set. State and transition operations
  address a machine by passing its name as the layer.
* Select a transition and drag the overlap chart to change duration. The
  slider auditions the fade at the chosen source phase. **Live** returns to
  normal evaluation. For 2D blends choose an interpolation method, axis limits
  and snap intervals. The enlarged plot shows triangle edges and sample
  influence. In direct mode, assign float inputs to individual samples.
* **Debug** shows recorded decisions, frame clocks and active numeric
  properties. Pause to edit a layer's per-property mask. Property weights
  use the prefix `property:` in the layer mask. Unlisted properties keep full
  influence. The preview recomputes mix and apply timings when reviewing a
  frame. Only the graph update timing belongs to the original recording.
  The panel reports animation contributions before subsequent game systems.
* Register event handlers with Registry.on_animation_cue. Scalars and nested
  named tuples supply default values for generated controls. Pass an example
  for custom serializable payloads. Other structures retain a JSON editor.
  Validation in preview does not dispatch the handler.
* Search includes asset labels, paths and references. Standalone clips are
  paged at 80 rows. Set GARNET_ANIMATION_BENCH=1 when running
  `crystal spec -Dpreview_mt -Dexecution_context spec/animation_mode_spec.cr`
  to print filter and projection timings and the cost of a single-key
  edit through the following workspace frame in a 50,000-key clip. Use
  `--release` for performance measurements. These CPU timings exclude
  window event delivery and GPU presentation.
