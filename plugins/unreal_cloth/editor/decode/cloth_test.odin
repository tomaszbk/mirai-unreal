package unreal_cloth_decode

import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import mcloth "plugins:cloth/runtime"
import fixture "project:plugins/unreal/editor/fixture/files"
import unreal "project:plugins/unreal/editor/package"

@(test)
cooked_cloth_emits_proxy_mesh_component_and_bone_local_colliders :: proc(t: ^testing.T) {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc := mem.dynamic_arena_allocator(&arena)

    doc := `{
        "schema": "ue5parse.cloth/1",
        "name": "TestCape",
        "package": "/Game/Capes/SK_Cape",
        "space": "mirai",
        "config": {
            "edge_stiffness": 1.0,
            "bend_stiffness": 0.9,
            "tether_stiffness": 1.0,
            "tether_scale": 1.05,
            "damping": 0.02,
            "local_damping": 0.08,
            "drag": 2.4,
            "lift": 0.5,
            "gravity_scale": 1.0,
            "anim_drive_stiffness": 0.2,
            "collision_thickness_m": 0.015,
            "friction": 0.25,
            "inertia_scale": 0.6,
            "subdivision_count": 6
        },
        "mesh": {
            "vertices": [
                [0.0, 1.0, 0.0],
                [0.5, 1.0, 0.0],
                [0.0, 0.0, 0.0],
                [0.5, 0.0, 0.0]
            ],
            "normals": [
                [0.0, 0.0, -1.0],
                [0.0, 0.0, -1.0],
                [0.0, 0.0, -1.0],
                [0.0, 0.0, -1.0]
            ],
            "indices": [0, 1, 2, 1, 3, 2],
            "weight_maps": {
                "max_distance_m": [0.0, 0.0, 0.5, 1.0],
                "backstop_distance_m": [0.0, 0.0, 0.04, 0.04],
                "backstop_radius_m": [0.0, 0.0, 0.12, 0.12]
            }
        },
        "colliders": [
            {
                "bone": "pelvis",
                "kind": "capsule",
                "point_a": [0.0, -0.05, 0.02],
                "point_b": [0.0, 0.05, 0.02],
                "radius": 0.14,
                "friction": 0.25
            },
            {
                "bone": "SPINE_01",
                "kind": "sphere",
                "point_a": [0.0, 0.0, 0.01],
                "point_b": [0.0, 0.0, 0.01],
                "radius": 0.13,
                "friction": 0.25
            },
            {
                "bone": "nonexistent_bone",
                "kind": "sphere",
                "point_a": [0.0, 0.0, 0.0],
                "point_b": [0.0, 0.0, 0.0],
                "radius": 0.1,
                "friction": 0.2
            }
        ]
    }`

    bones := []string{"root", "pelvis", "spine_01", "spine_02"}
    proxy_id := base.asset_id_named("test-cape-proxy")
    res, err := cooked_cloth_translate(doc, bones, proxy_id, alloc)
    if !testing.expect(t, err == nil, "cooked cloth translates cleanly") {return}
    defer cooked_cloth_destroy(&res)

    testing.expect_value(t, res.proxy_id, proxy_id)
    testing.expect_value(t, res.cloth.proxy, proxy_id)
    testing.expect_value(t, res.cloth.weight_mode, mcloth.Cloth_Weight_Mode.Vertex_Color_A)
    testing.expectf(t, abs(res.cloth.max_distance - 1.0) < 1e-5, "max_distance %v", res.cloth.max_distance)
    testing.expect_value(t, res.cloth.substeps, u8(6))
    testing.expectf(t, abs(res.cloth.damping - 0.5) < 1e-4, "damping %v", res.cloth.damping)
    testing.expectf(t, abs(res.cloth.wind_drag - 2.4) < 1e-4, "wind_drag %v", res.cloth.wind_drag)
    testing.expectf(t, abs(res.cloth.wind_lift - 0.5) < 1e-4, "wind_lift %v", res.cloth.wind_lift)
    testing.expectf(t, abs(res.cloth.tether_scale - 1.05) < 1e-4, "tether_scale %v", res.cloth.tether_scale)
    testing.expectf(t, abs(res.cloth.collision_margin - 0.015) < 1e-5, "collision_margin %v", res.cloth.collision_margin)
    testing.expectf(t, abs(res.cloth.backstop_radius - 0.12) < 1e-5, "backstop_radius %v", res.cloth.backstop_radius)
    testing.expectf(t, abs(res.cloth.backstop_distance - 0.04) < 1e-5, "backstop_distance %v", res.cloth.backstop_distance)

    testing.expect_value(t, res.colliders.count, u32(2))
    testing.expect_value(t, res.dropped_colliders, 1)
    testing.expect_value(t, res.colliders.items[0].bone, i32(1))
    testing.expect_value(t, res.colliders.items[0].kind, mcloth.Cloth_Collider_Kind.Capsule)
    testing.expectf(t, abs(res.colliders.items[0].radius - 0.14) < 1e-5, "capsule radius %v", res.colliders.items[0].radius)
    testing.expect_value(t, res.colliders.items[1].bone, i32(2))
    testing.expect_value(t, res.colliders.items[1].kind, mcloth.Cloth_Collider_Kind.Sphere)

    // Round-trip proxy .mesh binary through asset.asset_open + asset.mesh_view
    // and feed directly into plugins/cloth CPU topology builder.
    types: asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    a: asset.Asset
    if !testing.expect_value(t, asset.asset_open(&a, res.proxy_mesh_bytes), asset.Error.None) {return}
    defer asset.asset_close(&a)
    view, verr := asset.mesh_view(&a, &types)
    if !testing.expect_value(t, verr, asset.Error.None) {return}
    testing.expect(t, .Has_Colors in view.flags, "proxy .mesh carries Has_Colors")
    testing.expect_value(t, view.info.triangle_count, u32(2))

    verts := make([dynamic]asset.Vertex, context.temp_allocator)
    indices := make([dynamic]u32, context.temp_allocator)
    if !testing.expect(t, asset.mesh_level_decode(view.geometry, 0, &verts, &indices), "mesh_level_decode succeeds") {return}
    pos := make([][3]f32, len(verts), context.temp_allocator)
    cols := make([]u32, len(verts), context.temp_allocator)
    for v, i in verts {pos[i] = v.position; cols[i] = v.color}

    weights, wok := mcloth.cloth_compute_weights(pos, cols, res.cloth.weight_mode, res.cloth.pin_axis, res.cloth.pin_band, context.temp_allocator)
    if !testing.expect(t, wok, "cloth_compute_weights succeeds on proxy .mesh") {return}
    topo, tok := mcloth.cloth_build_topology(pos, indices[:], weights, res.cloth.max_distance, res.cloth.tether_scale, context.temp_allocator)
    if !testing.expect(t, tok, "cloth_build_topology succeeds on proxy .mesh") {return}
    defer mcloth.cloth_topology_destroy(&topo)
    testing.expect_value(t, topo.pinned_count, u32(2))
    testing.expect_value(t, topo.free_count, u32(2))

    // Bind render vertices (offset slightly from the proxy sheet) onto the decoded proxy mesh.
    render_pos := [][3]f32{{0.1, 0.8, 0.01}, {0.4, 0.2, -0.01}}
    ptris, pbinds, bok := mcloth.cloth_bind_proxy(topo.particles, topo.vertex_to_particle, indices[:], render_pos, context.temp_allocator)
    if !testing.expect(t, bok, "cloth_bind_proxy binds render vertices to proxy .mesh") {return}
    testing.expect_value(t, len(ptris), 2)
    testing.expect_value(t, len(pbinds), len(render_pos))
}

@(test)
cooked_cloth_converts_spaces_caps_colliders_and_rejects_hostile_json :: proc(t: ^testing.T) {
    gltf_doc := `{
        "schema": "ue5parse.cloth/1",
        "name": "GltfCape",
        "space": "gltf",
        "config": {"use_legacy_backstop": true},
        "mesh": {
            "vertices": [[1.0, 2.0, 3.0], [1.0, 2.0, 4.0], [1.0, 1.0, 3.5]],
            "indices": [0, 1, 2],
            "weight_maps": {
                "max_distance_m": [0.0, 0.0, 0.8],
                "backstop_distance_m": [0.0, 0.0, 0.20],
                "backstop_radius_m": [0.0, 0.0, 0.15]
            }
        }
    }`
    src, serr := cooked_cloth_source_parse(gltf_doc, context.temp_allocator)
    if !testing.expect(t, serr == nil, "gltf cloth JSON parses") {return}
    testing.expectf(t, abs(src.vertices[0].x - 3.0) < 1e-5 && abs(src.vertices[0].y - 2.0) < 1e-5 && abs(src.vertices[0].z - (-1.0)) < 1e-5, "gltf->mirai %v", src.vertices[0])
    comp := cloth_component_from_source(&src, {})
    testing.expectf(t, abs(comp.backstop_radius - 0.15) < 1e-5, "legacy backstop radius %v", comp.backstop_radius)
    testing.expectf(t, abs(comp.backstop_distance - 0.05) < 1e-5, "legacy backstop subtracts radius: %v", comp.backstop_distance)

    many := make([]Cloth_Collider_Source, 20, context.temp_allocator)
    for &c in many {
        c = {bone = "pelvis", kind = .Sphere, point_a = {0, 0, 0}, point_b = {0, 0, 0}, radius = 0.1, friction = 0.2}
    }
    src.colliders = many
    cols, dropped := cloth_colliders_from_source(&src, []string{"pelvis"})
    testing.expect_value(t, cols.count, u32(mcloth.CLOTH_COLLIDERS_MAX))
    testing.expect_value(t, dropped, 4)

    hostile := []string{
        "",
        "not json",
        "{}",
        `{"schema":"ue5parse.cloth/999","mesh":{"vertices":[[0,0,0],[1,0,0],[0,1,0]],"indices":[0,1,2]}}`,
        `{"schema":"ue5parse.cloth/1","mesh":{"vertices":[[0,0,0]],"indices":[0,0,99]}}`,
        `{"schema":"ue5parse.cloth/1","mesh":{"vertices":[[0,0,0],[1,0,0],[0,1,0]],"indices":[0,1]}}`,
    }
    for h in hostile {
        _, herr := cooked_cloth_translate(h, nil, {}, context.temp_allocator)
        testing.expectf(t, herr != nil, "hostile input must fail: %s", h)
    }
}

@(test)
uncooked_clothing_asset_and_physics_asset_decode_from_uasset :: proc(t: ^testing.T) {
    w := fixture.writer_make({ue5 = 1008, package_name = "/Game/Capes/SK_Cape"})

    cloth_cls := fixture.script_class(&w, "/Script/ClothingSystemRuntimeCommon", "ClothingAssetCommon")
    cfg_cls := fixture.script_class(&w, "/Script/ChaosCloth", "ChaosClothConfig")
    pa_cls := fixture.script_class(&w, "/Script/Engine", "PhysicsAsset")
    body_cls := fixture.script_class(&w, "/Script/Engine", "SkeletalBodySetup")

    // Export 1: ChaosClothConfig
    cfg_props := fixture.bytes_make()
    fixture.float_property(&cfg_props, &w, "DampingCoefficient", 0.04)
    fixture.float_property(&cfg_props, &w, "FrictionCoefficient", 0.3)
    drag_st := fixture.bytes_make()
    fixture.float_property(&drag_st, &w, "Low", 1.8)
    fixture.struct_property(&cfg_props, &w, "Drag", "ChaosClothWeightedValue", &drag_st)
    fixture.none(&cfg_props, &w)
    cfg_ref := fixture.export_add(&w, {class = cfg_cls, name = "ChaosClothConfig", data = cfg_props.data[:]})

    // Export 2: SkeletalBodySetup (pelvis sphere R=15 cm at (10, 20, 30) cm)
    body_props := fixture.bytes_make()
    fixture.name_property(&body_props, &w, "BoneName", "pelvis")
    sphere := fixture.bytes_make()
    fixture.vector_property(&sphere, &w, "Center", {10, 20, 30})
    fixture.float_property(&sphere, &w, "Radius", 15)
    agg := fixture.bytes_make()
    fixture.struct_array_property(&agg, &w, "SphereElems", "KSphereElem", {sphere})
    fixture.struct_property(&body_props, &w, "AggGeom", "KAggregateGeom", &agg)
    fixture.none(&body_props, &w)
    body_ref := fixture.export_add(&w, {class = body_cls, name = "SkeletalBodySetup_0", data = body_props.data[:]})

    // Export 3: PhysicsAsset
    pa_props := fixture.bytes_make()
    fixture.objects_property(&pa_props, &w, "SkeletalBodySetups", {body_ref})
    fixture.none(&pa_props, &w)
    pa_ref := fixture.export_add(&w, {class = pa_cls, name = "PA_Cloth", data = pa_props.data[:]})

    // Export 4: ClothingAssetCommon
    pm := fixture.bytes_make()
    v_elems := fixture.bytes_make()
    fixture.put_f32(&v_elems, 0); fixture.put_f32(&v_elems, 0); fixture.put_f32(&v_elems, 100)
    fixture.put_f32(&v_elems, 0); fixture.put_f32(&v_elems, 50); fixture.put_f32(&v_elems, 100)
    fixture.put_f32(&v_elems, 0); fixture.put_f32(&v_elems, 25); fixture.put_f32(&v_elems, 0)
    v_inner := fixture.bytes_make()
    fixture.tag(&v_inner, &w, "Vertices", "StructProperty", len(v_elems.data), {struct_name = "Vector3f"})
    fixture.tag(&pm, &w, "Vertices", "ArrayProperty", 4 + len(v_inner.data) + len(v_elems.data), {inner = "StructProperty"})
    fixture.put_u32(&pm, 3)
    fixture.put_bytes(&pm, v_inner.data[:])
    fixture.put_bytes(&pm, v_elems.data[:])

    fixture.tag(&pm, &w, "Indices", "ArrayProperty", 4 + 3 * 4, {inner = "UInt32Property"})
    fixture.put_u32(&pm, 3)
    fixture.put_u32(&pm, 0); fixture.put_u32(&pm, 1); fixture.put_u32(&pm, 2)

    wm_data := fixture.bytes_make()
    fixture.put_u32(&wm_data, 0)
    fixture.put_u32(&wm_data, 1)
    fixture.put_u32(&wm_data, 1) // MaxDistance
    pwm := fixture.bytes_make()
    fixture.tag(&pwm, &w, "Values", "ArrayProperty", 4 + 3 * 4, {inner = "FloatProperty"})
    fixture.put_u32(&pwm, 3)
    fixture.put_f32(&pwm, 0); fixture.put_f32(&pwm, 0); fixture.put_f32(&pwm, 75)
    fixture.none(&pwm, &w)
    fixture.put_bytes(&wm_data, pwm.data[:])
    fixture.tag(&pm, &w, "WeightMaps", "MapProperty", len(wm_data.data), {inner = "UInt32Property", value = "StructProperty"})
    fixture.put_bytes(&pm, wm_data.data[:])

    lod0 := fixture.bytes_make()
    fixture.struct_property(&lod0, &w, "PhysicalMeshData", "ClothPhysicalMeshData", &pm)
    fixture.none(&lod0, &w)
    fixture.put_u32(&lod0, 0)
    fixture.put_u32(&lod0, 0)
    lod_inner := fixture.bytes_make()
    fixture.tag(&lod_inner, &w, "LodData", "StructProperty", len(lod0.data), {struct_name = "ClothLODDataCommon"})

    cc_data := fixture.bytes_make()
    fixture.put_u32(&cc_data, 0)
    fixture.put_u32(&cc_data, 1)
    fixture.put_name(&cc_data, &w, "ChaosClothConfig")
    fixture.put_i32(&cc_data, cfg_ref)

    cloth_props := fixture.bytes_make()
    fixture.object_property(&cloth_props, &w, "PhysicsAsset", pa_ref)
    fixture.tag(&cloth_props, &w, "ClothConfigs", "MapProperty", len(cc_data.data), {inner = "NameProperty", value = "ObjectProperty"})
    fixture.put_bytes(&cloth_props, cc_data.data[:])
    fixture.tag(&cloth_props, &w, "LodData", "ArrayProperty", 4 + len(lod_inner.data) + len(lod0.data), {inner = "StructProperty"})
    fixture.put_u32(&cloth_props, 1)
    fixture.put_bytes(&cloth_props, lod_inner.data[:])
    fixture.put_bytes(&cloth_props, lod0.data[:])
    fixture.none(&cloth_props, &w)
    cloth_ref := fixture.export_add(&w, {class = cloth_cls, name = "CapeCloth", data = cloth_props.data[:]})

    raw := fixture.package_bytes(&w)
    pkg, perr := unreal.package_open(raw, allocator = context.temp_allocator)
    if !testing.expectf(t, perr.code == .None, "package_open: %v %s", perr.code, perr.field) {return}
    defer unreal.package_destroy(&pkg)

    src, ok := uncooked_cloth_asset_read(&pkg, int(cloth_ref) - 1, 0, nil, context.temp_allocator)
    if !testing.expect(t, ok, "uncooked ClothingAssetCommon decoded") {return}
    testing.expect_value(t, len(src.vertices), 3)
    testing.expect_value(t, len(src.indices), 3)
    testing.expect_value(t, len(src.max_distance_m), 3)
    testing.expectf(t, abs(src.max_distance_m[2] - 0.75) < 1e-5, "max_distance_m %v", src.max_distance_m[2])
    testing.expectf(t, abs(src.config.drag - 1.8) < 1e-4, "drag %v", src.config.drag)
    testing.expect_value(t, len(src.colliders), 1)
    testing.expect_value(t, src.colliders[0].bone, "pelvis")
    testing.expectf(t, abs(src.colliders[0].point_a.x - 0.20) < 1e-5 && abs(src.colliders[0].point_a.y - 0.30) < 1e-5 && abs(src.colliders[0].point_a.z - (-0.10)) < 1e-5, "collider pos %v", src.colliders[0].point_a)
    testing.expectf(t, abs(src.colliders[0].radius - 0.15) < 1e-5, "collider radius %v", src.colliders[0].radius)

    // Verify the decoded uncooked Cloth_Source builds a valid proxy .mesh too.
    proxy_id := base.asset_id_named("uncooked-cape-proxy")
    bytes, max_d, merr := cloth_proxy_mesh_bytes(&src, proxy_id, nil, context.temp_allocator)
    testing.expect_value(t, merr, asset.Error.None)
    testing.expect(t, len(bytes) > 0, "uncooked proxy .mesh encoded")
    testing.expectf(t, abs(max_d - 0.75) < 1e-5, "max_d %v", max_d)
}
