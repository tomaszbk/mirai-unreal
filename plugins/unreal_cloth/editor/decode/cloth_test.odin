package unreal_cloth_decode

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"
import mcloth "plugins:cloth/runtime"
import fixture "project:plugins/unreal/editor/fixture/files"
import unreal "project:plugins/unreal/editor/package"

@(test)
cooked_cloth_emits_skinned_proxy_4ch_rgba_physical_config_and_tapered_colliders :: proc(t: ^testing.T) {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc := mem.dynamic_arena_allocator(&arena)

    doc := `{
        "schema": "ue5parse.cloth/1",
        "name": "TestCape",
        "package": "/Game/Capes/SK_Cape",
        "space": "mirai",
        "reference_bone_index": 1,
        "used_bone_names": ["pelvis", "spine_01", "spine_02"],
        "used_bone_indices": [1, 2, 3],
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
            "anim_drive_stiffness": 0.0,
            "anim_drive_stiffness_high": 0.2,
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
                "backstop_distance_m": [0.0, 0.0, 0.02, 0.08],
                "backstop_radius_m": [0.0, 0.0, 0.06, 0.12],
                "anim_drive_stiffness": [0.0, 0.25, 0.5, 1.0]
            },
            "bone_data": [
                {"indices": [0], "skeleton_indices": [1], "weights": [1.0]},
                {"indices": [0, 1], "skeleton_indices": [1, 2], "weights": [0.7, 0.3]},
                {"indices": [1, 2], "skeleton_indices": [2, 3], "weights": [0.4, 0.6]},
                {"indices": [2], "skeleton_indices": [3], "weights": [1.0]}
            ]
        },
        "colliders": [
            {
                "bone": "pelvis",
                "kind": "capsule",
                "point_a": [0.0, -0.05, 0.02],
                "point_b": [0.0, 0.05, 0.02],
                "radius": 0.10,
                "radius_b": 0.16,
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

    // Verify parsed tapered radius_b before component translation.
    parsed, perr := cooked_cloth_source_parse(doc, alloc, bones)
    if !testing.expect(t, perr == nil, "cooked cloth source parses") {return}
    testing.expect_value(t, len(parsed.colliders), 3)
    testing.expectf(t, abs(parsed.colliders[0].radius - 0.10) < 1e-5, "tapered radius %v", parsed.colliders[0].radius)
    testing.expectf(t, abs(parsed.colliders[0].radius_b - 0.16) < 1e-5, "tapered radius_b %v", parsed.colliders[0].radius_b)
    testing.expect_value(t, len(parsed.bone_data), 4)
    // Vertex 3 used local index [2] -> mapped through used_bone_indices[2] == 3.
    testing.expect_value(t, parsed.bone_data[3].indices[0], u16(3))

    skel_id := base.asset_id_named("test-cape-skeleton")
    res, err := cooked_cloth_translate(doc, bones, proxy_id, alloc, skeleton_id = skel_id)
    if !testing.expect(t, err == nil, "cooked cloth translates cleanly") {return}
    defer cooked_cloth_destroy(&res)

    testing.expect_value(t, res.proxy_id, proxy_id)
    testing.expect_value(t, res.cloth.proxy, proxy_id)
    testing.expect_value(t, res.cloth.weight_mode, mcloth.Cloth_Weight_Mode.Vertex_Colors)
    testing.expectf(t, abs(res.cloth.max_distance - 1.0) < 1e-5, "max_distance %v", res.cloth.max_distance)
    testing.expect_value(t, res.cloth.substeps, u8(6))

    // Exact SI physical conversions:
    // - damping = -60 * (ln(1 - 0.02) + ln(1 - 0.08))
    want_damp := f32(-60.0 * (math.ln(f64(0.98)) + math.ln(f64(0.92))))
    testing.expectf(t, abs(res.cloth.damping - want_damp) < 1e-3, "damping %v vs %v", res.cloth.damping, want_damp)
    // - quadratic aerodynamics dimensionless Cd / Cl
    testing.expectf(t, abs(res.cloth.drag - 2.4) < 1e-4, "drag Cd %v", res.cloth.drag)
    testing.expectf(t, abs(res.cloth.lift - 0.5) < 1e-4, "lift Cl %v", res.cloth.lift)
    // - XPBD compliance with exponential stiffness curve k_eff = (1000^k - 1)/999:
    //   edge_stiffness=1.0 -> 0.0; bend_stiffness=0.9 -> ((1-k_eff)/k_eff)*(16/(3*rho*A^2))*sub_dt^2
    //   area = 0.5 m^2, nv = 4 => A = 0.125 m^2, rho = CLOTH_DEFAULT.density (0.35), sub_dt = 1/360 s
    k_eff := (math.pow(1000.0, 0.9) - 1.0) / 999.0
    want_bend := f32(((1.0 - k_eff) / k_eff) * (16.0 / (3.0 * f64(mcloth.CLOTH_DEFAULT.density) * 0.125 * 0.125)) * (1.0 / (360.0 * 360.0)))
    testing.expectf(t, abs(res.cloth.stretch_compliance) < 1e-7, "stretch_compliance %v", res.cloth.stretch_compliance)
    testing.expectf(t, abs(res.cloth.bend_compliance - want_bend) < 1e-4, "bend_compliance %v vs %v", res.cloth.bend_compliance, want_bend)
    // - anim_drive = -60 * ln(1 - 0.2)
    want_drive := f32(-60.0 * math.ln(f64(0.8)))
    testing.expectf(t, abs(res.cloth.anim_drive - want_drive) < 1e-3, "anim_drive %v vs %v", res.cloth.anim_drive, want_drive)
    testing.expectf(t, abs(res.cloth.tether_scale - 1.05) < 1e-4, "tether_scale %v", res.cloth.tether_scale)
    testing.expectf(t, abs(res.cloth.inertia_scale - 0.6) < 1e-4, "inertia_scale %v", res.cloth.inertia_scale)
    testing.expectf(t, abs(res.cloth.collision_margin - 0.015) < 1e-5, "collision_margin %v", res.cloth.collision_margin)
    // Exact per-channel scales (max, NOT averaged!):
    testing.expectf(t, abs(res.cloth.backstop_radius - 0.12) < 1e-5, "backstop_radius scale %v", res.cloth.backstop_radius)
    testing.expectf(t, abs(res.cloth.backstop_distance - 0.08) < 1e-5, "backstop_distance scale %v", res.cloth.backstop_distance)

    testing.expect_value(t, res.colliders.count, u32(2))
    testing.expect_value(t, res.dropped_colliders, 1)
    testing.expect_value(t, res.colliders.items[0].bone, i32(1))
    testing.expect_value(t, res.colliders.items[0].kind, mcloth.Cloth_Collider_Kind.Capsule)
    testing.expectf(t, abs(res.colliders.items[0].radius - 0.10) < 1e-5, "capsule radius %v", res.colliders.items[0].radius)
    testing.expectf(t, abs(res.colliders.items[0].radius_b - 0.16) < 1e-5, "capsule radius_b %v", res.colliders.items[0].radius_b)
    testing.expect_value(t, res.colliders.items[1].bone, i32(2))
    testing.expect_value(t, res.colliders.items[1].kind, mcloth.Cloth_Collider_Kind.Sphere)

    // Round-trip proxy .mesh binary through asset.asset_open + asset.mesh_view:
    // verify .Skinned + .Has_Colors, skin influences, 4-channel RGBA preservation,
    // outward winding, and plugins/cloth CPU topology + proxy bind.
    types: asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    a: asset.Asset
    if !testing.expect_value(t, asset.asset_open(&a, res.proxy_mesh_bytes), asset.Error.None) {return}
    defer asset.asset_close(&a)
    view, verr := asset.mesh_view(&a, &types)
    if !testing.expect_value(t, verr, asset.Error.None) {return}
    testing.expect(t, .Has_Colors in view.flags, "proxy .mesh carries Has_Colors")
    testing.expect(t, .Skinned in view.flags, "proxy .mesh carries Skinned")
    testing.expect(t, len(view.skin) == int(view.info.vertex_count), "proxy .mesh carries skin vertex stream")
    testing.expect(t, len(view.joints) >= 4, "proxy .mesh carries skeleton joints")
    testing.expect_value(t, view.info.triangle_count, u32(2))

    // Every quantized skin vertex sums to 255 and references valid joints.
    for sv in view.skin {
        sum := 0
        for w in sv.weights {sum += int(w)}
        testing.expect_value(t, sum, 255)
    }

    verts := make([dynamic]asset.Vertex, context.temp_allocator)
    indices := make([dynamic]u32, context.temp_allocator)
    if !testing.expect(t, asset.mesh_level_decode(view.geometry, 0, &verts, &indices), "mesh_level_decode succeeds") {return}

    // Verify all 4 RGBA channels vary independently per vertex (no averaging / dropping).
    found_mid := false
    found_max := false
    for v in verts {
        r := v.color & 0xff
        g := (v.color >> 8) & 0xff
        b := (v.color >> 16) & 0xff
        al := (v.color >> 24) & 0xff
        // Vertex at (0, 0, 0): max_dist=0.5/1.0 (R=128), backstop_dist=0.02/0.08 (G=64), backstop_rad=0.06/0.12 (B=128), anim_drive=0.5/1.0 (A=128)
        if abs(v.position.x) < 1e-3 && abs(v.position.y) < 1e-3 {
            testing.expect_value(t, r, u32(128))
            testing.expect_value(t, g, u32(64))
            testing.expect_value(t, b, u32(128))
            testing.expect_value(t, al, u32(128))
            found_mid = true
        }
        // Vertex at (0.5, 0, 0): max_dist=1.0 (R=255), backstop_dist=0.08 (G=255), backstop_rad=0.12 (B=255), anim_drive=1.0 (A=255)
        if abs(v.position.x - 0.5) < 1e-3 && abs(v.position.y) < 1e-3 {
            testing.expect_value(t, r, u32(255))
            testing.expect_value(t, g, u32(255))
            testing.expect_value(t, b, u32(255))
            testing.expect_value(t, al, u32(255))
            found_max = true
        }
    }
    testing.expect(t, found_mid && found_max, "decoded proxy .mesh preserves all 4 RGBA weight channels per vertex")

    // Verify outward triangle winding: cross(p1 - p0, p2 - p0) agrees with vertex normal (dot > 0.99).
    for tri := 0; tri + 2 < len(indices); tri += 3 {
        v0, v1, v2 := verts[indices[tri]], verts[indices[tri + 1]], verts[indices[tri + 2]]
        gn := linalg.normalize(linalg.cross(v1.position - v0.position, v2.position - v0.position))
        vn := mm.normal_unpack(v0.normal)
        dp := linalg.dot(gn, vn)
        testing.expectf(t, dp > 0.99, "proxy triangle %d geometric normal must agree with vertex normal (dot=%v)", tri / 3, dp)
    }

    pos := make([][3]f32, len(verts), context.temp_allocator)
    cols := make([]u32, len(verts), context.temp_allocator)
    for v, i in verts {pos[i] = v.position; cols[i] = v.color}

    maps, wok := mcloth.cloth_compute_maps(pos, cols, res.cloth.weight_mode, res.cloth.pin_axis, res.cloth.pin_band, context.temp_allocator)
    if !testing.expect(t, wok, "cloth_compute_maps succeeds on proxy .mesh") {return}
    topo, tok := mcloth.cloth_build_topology(mcloth.Cloth_Sim_Mesh{
        positions = pos,
        indices   = indices[:],
        maps      = maps,
        skin      = view.skin,
    }, context.temp_allocator)
    if !testing.expect(t, tok, "cloth_build_topology succeeds on proxy .mesh") {return}
    defer mcloth.cloth_topology_destroy(&topo)
    testing.expect_value(t, topo.pinned_count, u32(2))
    testing.expect_value(t, topo.free_count, u32(2))

    render_pos := [][3]f32{{0.1, 0.8, 0.01}, {0.4, 0.2, -0.01}}
    pbinds, bok := mcloth.cloth_bind_proxy(&topo, render_pos, res.cloth.bind_distance, context.temp_allocator)
    if !testing.expect(t, bok, "cloth_bind_proxy binds render vertices to proxy .mesh") {return}
    testing.expect_value(t, len(topo.tris), 2)
    testing.expect_value(t, len(pbinds), len(render_pos))
}

@(test)
cooked_cloth_converts_spaces_selects_closest_colliders_fixes_winding_and_rejects_hostile :: proc(t: ^testing.T) {
    // 1. Legacy backstop + glTF -> Mirai coordinate conversion + inverted winding auto-fix.
    gltf_doc := `{
        "schema": "ue5parse.cloth/1",
        "name": "GltfCape",
        "space": "gltf",
        "config": {"use_legacy_backstop": true},
        "mesh": {
            "vertices": [[1.0, 2.0, 3.0], [1.0, 2.0, 4.0], [1.0, 1.0, 3.5]],
            "normals": [[-1.0, 0.0, 0.0], [-1.0, 0.0, 0.0], [-1.0, 0.0, 0.0]],
            "indices": [0, 2, 1],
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

    // Verify inverted indices are flipped in proxy .mesh so geometric normal matches vertex normal (dot > 0.99).
    mesh_bytes, _, merr := cloth_proxy_mesh_bytes(&src, base.asset_id_named("gltf-winding"), nil, context.temp_allocator)
    if !testing.expect_value(t, merr, asset.Error.None) {return}
    types: asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    a: asset.Asset
    if !testing.expect_value(t, asset.asset_open(&a, mesh_bytes), asset.Error.None) {return}
    defer asset.asset_close(&a)
    view, verr := asset.mesh_view(&a, &types)
    if !testing.expect_value(t, verr, asset.Error.None) {return}
    dverts := make([dynamic]asset.Vertex, context.temp_allocator)
    didx := make([dynamic]u32, context.temp_allocator)
    if !testing.expect(t, asset.mesh_level_decode(view.geometry, 0, &dverts, &didx), "decode inverted proxy") {return}
    gn := linalg.normalize(linalg.cross(dverts[didx[1]].position - dverts[didx[0]].position, dverts[didx[2]].position - dverts[didx[0]].position))
    vn := mm.normal_unpack(dverts[didx[0]].normal)
    testing.expectf(t, linalg.dot(gn, vn) > 0.99, "inverted proxy triangle must flip to match vertex normal (dot=%v)", linalg.dot(gn, vn))

    // 2. Proximity-based collider selection: 24 colliders where the LAST 16 are closest to the cloth proxy!
    proxy_src := Cloth_Source{
        name     = "ProxTest",
        vertices = {{0, 1, 0}, {0.5, 1, 0}, {0, 0, 0}},
        indices  = {0, 1, 2},
    }
    many := make([]Cloth_Collider_Source, 24, context.temp_allocator)
    for i in 0 ..< 8 {
        // First 8 are far away (10..17 metres away).
        dist := f32(10 + i)
        many[i] = {bone = "far_bone", kind = .Sphere, point_a = {dist, 0, 0}, point_b = {dist, 0, 0}, radius = 0.1, friction = 0.2}
    }
    for i in 0 ..< 16 {
        // Last 16 are right next to the proxy (0.05..0.80 m away).
        dist := f32(i + 1) * 0.05
        many[8 + i] = {bone = "near_bone", kind = .Sphere, point_a = {0, 0.5, dist}, point_b = {0, 0.5, dist}, radius = 0.1, friction = 0.2}
    }
    proxy_src.colliders = many
    cols, dropped := cloth_colliders_from_source(&proxy_src, []string{"far_bone", "near_bone"})
    testing.expect_value(t, cols.count, u32(mcloth.CLOTH_COLLIDERS_MAX))
    testing.expect_value(t, dropped, 8)
    for k in 0 ..< int(cols.count) {
        testing.expect_value(t, cols.items[k].bone, i32(1)) // every kept collider is near_bone (1), not far_bone (0)
    }

    // 3. Hostile JSON rejection.
    hostile := []string{
        "",
        "not json",
        "{}",
        `{"schema":"ue5parse.cloth/999","mesh":{"vertices":[[0,0,0],[1,0,0],[0,1,0]],"indices":[0,1,2]}}`,
        `{"schema":"ue5parse.cloth/1","mesh":{"vertices":[[0,0,0]],"indices":[0,0,99]}}`,
        `{"schema":"ue5parse.cloth/1","mesh":{"vertices":[[0,0,0],[1,0,0],[0,1,0]],"indices":[0,1]}}`,
        `{"schema":"ue5parse.cloth/1","mesh":{"vertices":[[0,0,0],[1,0,0],[0,1,0]],"indices":[0,1,2],"bone_data":[{"indices":[0],"weights":[1.0]}]}}`,
    }
    for h in hostile {
        _, herr := cooked_cloth_translate(h, nil, {}, context.temp_allocator)
        testing.expectf(t, herr != nil, "hostile input must fail: %s", h)
    }
}

@(private="file")
put_indexed_tag :: proc(b: ^fixture.Bytes, w: ^fixture.Writer, property, type: string, size: int, array_index: u32) {
    fixture.put_name(b, w, property)
    fixture.put_name(b, w, type)
    fixture.put_u32(b, u32(size))
    fixture.put_u32(b, array_index)
    fixture.put_u8(b, 0)
}

@(test)
uncooked_clothing_asset_decodes_skin_weights_4ch_maps_and_tapered_capsules :: proc(t: ^testing.T) {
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
    ad_st := fixture.bytes_make()
    fixture.float_property(&ad_st, &w, "Low", 0.0)
    fixture.float_property(&ad_st, &w, "High", 0.5)
    fixture.struct_property(&cfg_props, &w, "AnimDriveStiffness", "ChaosClothWeightedValue", &ad_st)
    fixture.none(&cfg_props, &w)
    cfg_ref := fixture.export_add(&w, {class = cfg_cls, name = "ChaosClothConfig", data = cfg_props.data[:]})

    // Export 2: SkeletalBodySetup with SphereElem (R=15 cm) + TaperedCapsuleElem (Radius0=18 cm at +Z, Radius1=9 cm at -Z, Length=30 cm)
    body_props := fixture.bytes_make()
    fixture.name_property(&body_props, &w, "BoneName", "pelvis")
    sphere := fixture.bytes_make()
    fixture.vector_property(&sphere, &w, "Center", {10, 20, 30})
    fixture.float_property(&sphere, &w, "Radius", 15)
    tapered := fixture.bytes_make()
    fixture.vector_property(&tapered, &w, "Center", {0, 0, 50})
    fixture.float_property(&tapered, &w, "Radius0", 18)
    fixture.float_property(&tapered, &w, "Radius1", 9)
    fixture.float_property(&tapered, &w, "Length", 30)
    agg := fixture.bytes_make()
    fixture.struct_array_property(&agg, &w, "SphereElems", "KSphereElem", {sphere})
    fixture.struct_array_property(&agg, &w, "TaperedCapsuleElems", "KTaperedCapsuleElem", {tapered})
    fixture.struct_property(&body_props, &w, "AggGeom", "KAggregateGeom", &agg)
    fixture.none(&body_props, &w)
    body_ref := fixture.export_add(&w, {class = body_cls, name = "SkeletalBodySetup_0", data = body_props.data[:]})

    // Export 3: PhysicsAsset
    pa_props := fixture.bytes_make()
    fixture.objects_property(&pa_props, &w, "SkeletalBodySetups", {body_ref})
    fixture.none(&pa_props, &w)
    pa_ref := fixture.export_add(&w, {class = pa_cls, name = "PA_Cloth", data = pa_props.data[:]})

    // Export 4: ClothingAssetCommon with Vertices, Normals (UE +X outward for CW [0,1,2]), Indices, WeightMaps, and BoneData.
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

    n_elems := fixture.bytes_make()
    for _ in 0 ..< 3 {
        fixture.put_f32(&n_elems, 1); fixture.put_f32(&n_elems, 0); fixture.put_f32(&n_elems, 0)
    }
    n_inner := fixture.bytes_make()
    fixture.tag(&n_inner, &w, "Normals", "StructProperty", len(n_elems.data), {struct_name = "Vector3f"})
    fixture.tag(&pm, &w, "Normals", "ArrayProperty", 4 + len(n_inner.data) + len(n_elems.data), {inner = "StructProperty"})
    fixture.put_u32(&pm, 3)
    fixture.put_bytes(&pm, n_inner.data[:])
    fixture.put_bytes(&pm, n_elems.data[:])

    fixture.tag(&pm, &w, "Indices", "ArrayProperty", 4 + 3 * 4, {inner = "UInt32Property"})
    fixture.put_u32(&pm, 3)
    fixture.put_u32(&pm, 0); fixture.put_u32(&pm, 1); fixture.put_u32(&pm, 2)

    wm_data := fixture.bytes_make()
    fixture.put_u32(&wm_data, 0)
    fixture.put_u32(&wm_data, 2) // MaxDistance + AnimDriveStiffness
    fixture.put_u32(&wm_data, 1) // MaxDistance
    pwm1 := fixture.bytes_make()
    fixture.tag(&pwm1, &w, "Values", "ArrayProperty", 4 + 3 * 4, {inner = "FloatProperty"})
    fixture.put_u32(&pwm1, 3)
    fixture.put_f32(&pwm1, 0); fixture.put_f32(&pwm1, 0); fixture.put_f32(&pwm1, 75)
    fixture.none(&pwm1, &w)
    fixture.put_bytes(&wm_data, pwm1.data[:])
    fixture.put_u32(&wm_data, 4) // AnimDriveStiffness
    pwm4 := fixture.bytes_make()
    fixture.tag(&pwm4, &w, "Values", "ArrayProperty", 4 + 3 * 4, {inner = "FloatProperty"})
    fixture.put_u32(&pwm4, 3)
    fixture.put_f32(&pwm4, 0); fixture.put_f32(&pwm4, 0.5); fixture.put_f32(&pwm4, 1.0)
    fixture.none(&pwm4, &w)
    fixture.put_bytes(&wm_data, pwm4.data[:])
    fixture.tag(&pm, &w, "WeightMaps", "MapProperty", len(wm_data.data), {inner = "UInt32Property", value = "StructProperty"})
    fixture.put_bytes(&pm, wm_data.data[:])

    // BoneData: 3 ClothVertBoneData structs referencing UsedBoneIndices [4, 7].
    bd0 := fixture.bytes_make()
    fixture.int_property(&bd0, &w, "NumInfluences", 1)
    put_indexed_tag(&bd0, &w, "BoneIndices", "UInt16Property", 2, 0); fixture.put_u16(&bd0, 0)
    put_indexed_tag(&bd0, &w, "BoneWeights", "FloatProperty", 4, 0); fixture.put_f32(&bd0, 1.0)

    bd1 := fixture.bytes_make()
    fixture.int_property(&bd1, &w, "NumInfluences", 1)
    put_indexed_tag(&bd1, &w, "BoneIndices", "UInt16Property", 2, 0); fixture.put_u16(&bd1, 1)
    put_indexed_tag(&bd1, &w, "BoneWeights", "FloatProperty", 4, 0); fixture.put_f32(&bd1, 1.0)

    bd2 := fixture.bytes_make()
    fixture.int_property(&bd2, &w, "NumInfluences", 2)
    put_indexed_tag(&bd2, &w, "BoneIndices", "UInt16Property", 2, 0); fixture.put_u16(&bd2, 0)
    put_indexed_tag(&bd2, &w, "BoneIndices", "UInt16Property", 2, 1); fixture.put_u16(&bd2, 1)
    put_indexed_tag(&bd2, &w, "BoneWeights", "FloatProperty", 4, 0); fixture.put_f32(&bd2, 0.25)
    put_indexed_tag(&bd2, &w, "BoneWeights", "FloatProperty", 4, 1); fixture.put_f32(&bd2, 0.75)

    fixture.struct_array_property(&pm, &w, "BoneData", "ClothVertBoneData", {bd0, bd1, bd2})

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
    fixture.tag(&cloth_props, &w, "UsedBoneIndices", "ArrayProperty", 4 + 2 * 4, {inner = "IntProperty"})
    fixture.put_u32(&cloth_props, 2)
    fixture.put_i32(&cloth_props, 4)
    fixture.put_i32(&cloth_props, 7)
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
    testing.expect_value(t, len(src.anim_drive_stiffness), 3)
    testing.expectf(t, abs(src.max_distance_m[2] - 0.75) < 1e-5, "max_distance_m %v", src.max_distance_m[2])
    testing.expectf(t, abs(src.config.drag - 1.8) < 1e-4, "drag %v", src.config.drag)
    testing.expectf(t, abs(src.config.anim_drive_stiffness_high - 0.5) < 1e-4, "anim_drive_high %v", src.config.anim_drive_stiffness_high)

    // Verify uncooked BoneData mapped through UsedBoneIndices [4, 7] and sorted heaviest first.
    if !testing.expect_value(t, len(src.bone_data), 3) {return}
    testing.expect_value(t, src.bone_data[0].indices[0], u16(4))
    testing.expect_value(t, src.bone_data[1].indices[0], u16(7))
    testing.expect_value(t, src.bone_data[2].indices[0], u16(7)) // weight 0.75 first
    testing.expect_value(t, src.bone_data[2].indices[1], u16(4)) // weight 0.25 second
    testing.expectf(t, abs(src.bone_data[2].weights[0] - 0.75) < 1e-5, "v2 primary weight %v", src.bone_data[2].weights[0])

    // Verify both SphereElem AND TaperedCapsuleElem were decoded with distinct radius and radius_b.
    if !testing.expect_value(t, len(src.colliders), 2) {return}
    testing.expect_value(t, src.colliders[0].bone, "pelvis")
    testing.expect_value(t, src.colliders[0].kind, mcloth.Cloth_Collider_Kind.Sphere)
    testing.expectf(t, abs(src.colliders[0].radius - 0.15) < 1e-5, "sphere radius %v", src.colliders[0].radius)
    testing.expect_value(t, src.colliders[1].kind, mcloth.Cloth_Collider_Kind.Capsule)
    testing.expectf(t, abs(src.colliders[1].radius - 0.09) < 1e-5, "tapered radius (Radius1 at -Z) %v", src.colliders[1].radius)
    testing.expectf(t, abs(src.colliders[1].radius_b - 0.18) < 1e-5, "tapered radius_b (Radius0 at +Z) %v", src.colliders[1].radius_b)

    // Verify the decoded uncooked Cloth_Source builds a valid skinned proxy .mesh with outward winding.
    proxy_id := base.asset_id_named("uncooked-cape-proxy")
    skel_id := base.asset_id_named("uncooked-cape-skeleton")
    bytes, max_d, merr := cloth_proxy_mesh_bytes(&src, proxy_id, nil, context.temp_allocator, skeleton_id = skel_id)
    testing.expect_value(t, merr, asset.Error.None)
    testing.expect(t, len(bytes) > 0, "uncooked proxy .mesh encoded")
    testing.expectf(t, abs(max_d - 0.75) < 1e-5, "max_d %v", max_d)

    types: asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    a: asset.Asset
    if !testing.expect_value(t, asset.asset_open(&a, bytes), asset.Error.None) {return}
    defer asset.asset_close(&a)
    view, verr := asset.mesh_view(&a, &types)
    if !testing.expect_value(t, verr, asset.Error.None) {return}
    testing.expect(t, .Skinned in view.flags, "uncooked proxy .mesh is Skinned")
    testing.expect(t, len(view.joints) >= 8, "uncooked proxy .mesh carries joints up to bone 7")
    dverts := make([dynamic]asset.Vertex, context.temp_allocator)
    didx := make([dynamic]u32, context.temp_allocator)
    if !testing.expect(t, asset.mesh_level_decode(view.geometry, 0, &dverts, &didx), "decode uncooked proxy") {return}
    gn := linalg.normalize(linalg.cross(dverts[didx[1]].position - dverts[didx[0]].position, dverts[didx[2]].position - dverts[didx[0]].position))
    vn := mm.normal_unpack(dverts[didx[0]].normal)
    testing.expectf(t, linalg.dot(gn, vn) > 0.99, "uncooked converted triangle must point outward (dot=%v)", linalg.dot(gn, vn))

    // Cone tip (radius > 0, radius_b == 0) must stay a cone (oriented with radius=0 at point_a,
    // radius_b > 0 at point_b), never fattened into a uniform cylinder; anim_drive Low floor
    // must survive when the map contains zeros.
    cone_src := Cloth_Source{
        name                 = "ConeAndLowFloor",
        vertices             = {{0, 1, 0}, {0.5, 1, 0}, {0, 0, 0}},
        indices              = {0, 1, 2},
        anim_drive_stiffness = {0.0, 0.0, 1.0},
        config               = Cloth_Config_Source{
            anim_drive_stiffness      = 0.1,
            anim_drive_stiffness_high = 0.5,
        },
        colliders = {{
            bone     = "pelvis",
            kind     = .Capsule,
            point_a  = {0, 0, 0},
            point_b  = {0, 0.2, 0},
            radius   = 0.14,
            radius_b = 0.0,
            friction = 0.2,
        }},
    }
    cone_comp := cloth_component_from_source(&cone_src, base.asset_id_named("cone-proxy"))
    testing.expect_value(t, cone_comp.weight_mode, mcloth.Cloth_Weight_Mode.Vertex_Colors)
    want_peak_drive := f32(-60.0 * math.ln(0.5))
    testing.expectf(t, abs(cone_comp.anim_drive - want_peak_drive) < 1e-3, "anim_drive peak %v vs %v", cone_comp.anim_drive, want_peak_drive)
    cone_cols, cone_drop := cloth_colliders_from_source(&cone_src, {"pelvis"})
    testing.expect_value(t, cone_drop, 0)
    testing.expect_value(t, cone_cols.count, u32(1))
    testing.expectf(t, cone_cols.items[0].radius == 0, "cone tip radius must be 0, got %v", cone_cols.items[0].radius)
    testing.expectf(t, abs(cone_cols.items[0].radius_b - 0.14) < 1e-5, "cone base radius_b %v", cone_cols.items[0].radius_b)
    testing.expectf(t, abs(cone_cols.items[0].point_a.y - 0.2) < 1e-5, "swapped cone tip at point_a %v", cone_cols.items[0].point_a)
}
