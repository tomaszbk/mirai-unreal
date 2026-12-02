package unreal_cloth_decode

import "core:encoding/endian"
import "core:math"
import "core:mem"
import "core:strings"
import mm "mirai:std/math"
import cooked "project:plugins/unreal/editor/cooked"
import material "project:plugins/unreal/editor/material"
import umesh "project:plugins/unreal/editor/mesh"
import unreal "project:plugins/unreal/editor/package"

// Uncooked .uasset reader for UClothingAssetCommon, its ClothConfigs, and
// referenced UPhysicsAsset SkeletalBodySetups.

@(private="file")
le_i32 :: proc(b: []u8, at: int) -> (i32, bool) {
    if at < 0 || at + 4 > len(b) {return 0, false}
    v, ok := endian.get_i32(b[at:at + 4], .Little)
    return v, ok
}

@(private="file")
le_u32 :: proc(b: []u8, at: int) -> (u32, bool) {
    if at < 0 || at + 4 > len(b) {return 0, false}
    v, ok := endian.get_u32(b[at:at + 4], .Little)
    return v, ok
}

@(private="file")
le_f32 :: proc(b: []u8, at: int) -> (f32, bool) {
    u, ok := le_u32(b, at)
    if !ok {return 0, false}
    f := transmute(f32)u
    if math.is_nan(f) || math.is_inf(f) {return 0, false}
    return f, true
}

@(private="file")
prop_f32 :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, def: f32) -> f32 {
    item := unreal.property_find(p, list, name)
    if item == nil {return def}
    v, err := unreal.property_value(p, item)
    defer unreal.value_destroy(&v)
    if err.code != .None {return def}
    #partial switch v.kind {
    case .Real: return finite_f32(f32(v.real)) ? f32(v.real) : def
    case .Signed: return f32(v.signed)
    case .Unsigned: return f32(v.unsigned)
    }
    return def
}

@(private="file")
prop_bool :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, def: bool) -> bool {
    item := unreal.property_find(p, list, name)
    if item == nil {return def}
    v, err := unreal.property_value(p, item)
    defer unreal.value_destroy(&v)
    if err.code != .None || v.kind != .Boolean {return def}
    return v.boolean
}

prop_object_ref :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string) -> unreal.Object_Ref {
    item := unreal.property_find(p, list, name)
    if item == nil {return 0}
    v, err := unreal.property_value(p, item)
    defer unreal.value_destroy(&v)
    if err.code != .None || v.kind != .Object {return 0}
    return v.object
}

@(private="file")
prop_vec3 :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, def: [3]f32 = {}) -> ([3]f32, bool) {
    item := unreal.property_find(p, list, name)
    if item == nil {return def, false}
    v, err := unreal.property_value(p, item)
    defer unreal.value_destroy(&v)
    if err.code == .None && v.kind == .Real_Vector && v.vector_count >= 3 {
        out := [3]f32{f32(v.vector.x), f32(v.vector.y), f32(v.vector.z)}
        if finite3(out) {return out, true}
    }
    return def, false
}

@(private="file")
weighted_low :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, def: f32) -> f32 {
    item := unreal.property_find(p, list, name)
    if item == nil {return def}
    st, err := unreal.property_tagged_struct(p, item, true, context.temp_allocator)
    if err.code != .None {return def}
    defer unreal.properties_destroy(&st)
    return prop_f32(p, &st, "Low", def)
}

@(private="file")
weighted_range :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, def_low, def_high: f32) -> (low, high: f32) {
    item := unreal.property_find(p, list, name)
    if item == nil {return def_low, def_high}
    st, err := unreal.property_tagged_struct(p, item, true, context.temp_allocator)
    if err.code != .None {return def_low, def_high}
    defer unreal.properties_destroy(&st)
    low = prop_f32(p, &st, "Low", def_low)
    high = prop_f32(p, &st, "High", low)
    return low, high
}

@(private="file")
export_class_name :: proc(p: ^unreal.Package, ref: unreal.Object_Ref) -> string {
    if ref <= 0 || int(ref) > len(p.exports) {return ""}
    cls := p.exports[int(ref) - 1].class
    if cls < 0 && int(-cls) <= len(p.imports) {
        return unreal.name_plain(p, p.imports[int(-cls) - 1].object_name)
    }
    if cls > 0 && int(cls) <= len(p.exports) {
        return unreal.name_plain(p, p.exports[int(cls) - 1].object_name)
    }
    return ""
}

@(private="file")
config_apply_export :: proc(p: ^unreal.Package, ref: unreal.Object_Ref, cfg: ^Cloth_Config_Source) {
    if ref <= 0 || int(ref) > len(p.exports) {return}
    props, err := unreal.export_properties(p, int(ref) - 1, true, context.temp_allocator)
    if err.code != .None {return}
    defer unreal.properties_destroy(&props)
    cls := export_class_name(p, ref)
    switch {
    case strings.contains(cls, "ChaosClothSharedSimConfig"):
        sub := int(prop_f32(p, &props, "SubdivisionCount", f32(cfg.subdivision_count)))
        if sub > 0 && sub <= 32 {cfg.subdivision_count = sub}
    case strings.contains(cls, "ChaosClothConfig"):
        cfg.edge_stiffness = weighted_low(p, &props, "EdgeStiffnessWeighted", cfg.edge_stiffness)
        cfg.bend_stiffness = weighted_low(p, &props, "BendingStiffnessWeighted", cfg.bend_stiffness)
        cfg.tether_stiffness = weighted_low(p, &props, "TetherStiffness", cfg.tether_stiffness)
        cfg.tether_scale = weighted_low(p, &props, "TetherScale", cfg.tether_scale)
        cfg.damping = prop_f32(p, &props, "DampingCoefficient", cfg.damping)
        cfg.local_damping = prop_f32(p, &props, "LocalDampingCoefficient", cfg.local_damping)
        cfg.drag = weighted_low(p, &props, "Drag", cfg.drag)
        cfg.lift = weighted_low(p, &props, "Lift", cfg.lift)
        cfg.gravity_scale = prop_f32(p, &props, "GravityScale", cfg.gravity_scale)
        cfg.use_gravity_override = prop_bool(p, &props, "bUseGravityOverride", cfg.use_gravity_override)
        if g, gok := prop_vec3(p, &props, "Gravity"); gok {
            cfg.gravity = cooked.unreal_position_to_mirai(g)
        }
        cfg.anim_drive_stiffness, cfg.anim_drive_stiffness_high = weighted_range(p, &props, "AnimDriveStiffness", cfg.anim_drive_stiffness, cfg.anim_drive_stiffness_high)
        cfg.collision_thickness_m = prop_f32(p, &props, "CollisionThickness", cfg.collision_thickness_m * 100.0) * cooked.UNREAL_TO_MIRAI_SCALE
        cfg.friction = prop_f32(p, &props, "FrictionCoefficient", cfg.friction)
        if lv, lok := prop_vec3(p, &props, "LinearVelocityScale"); lok {
            cfg.inertia_scale = clamp((lv.x + lv.y + lv.z) / 3.0, 0, 1)
        }
        cfg.use_legacy_backstop = prop_bool(p, &props, "bUseLegacyBackstop", cfg.use_legacy_backstop)
    case strings.contains(cls, "ClothConfigNv"):
        if dv, dok := prop_vec3(p, &props, "Damping"); dok {cfg.damping = (dv.x + dv.y + dv.z) / 3.0}
        cfg.friction = prop_f32(p, &props, "Friction", cfg.friction)
        cfg.drag = prop_f32(p, &props, "WindDragCoefficient", cfg.drag)
        cfg.lift = prop_f32(p, &props, "WindLiftCoefficient", cfg.lift)
        cfg.gravity_scale = prop_f32(p, &props, "GravityScale", cfg.gravity_scale)
        cfg.use_gravity_override = prop_bool(p, &props, "bUseGravityOverride", cfg.use_gravity_override)
        if g, gok := prop_vec3(p, &props, "GravityOverride"); gok {cfg.gravity = cooked.unreal_position_to_mirai(g)}
        cfg.tether_stiffness = prop_f32(p, &props, "TetherStiffness", cfg.tether_stiffness)
        cfg.tether_scale = prop_f32(p, &props, "TetherLimit", cfg.tether_scale)
        cfg.collision_thickness_m = prop_f32(p, &props, "CollisionThickness", cfg.collision_thickness_m * 100.0) * cooked.UNREAL_TO_MIRAI_SCALE
        cfg.anim_drive_stiffness = prop_f32(p, &props, "AnimDriveSpringStiffness", cfg.anim_drive_stiffness)
    }
}

@(private="file")
vec3f_array_read :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, convert_pos: bool, allocator: mem.Allocator) -> ([][3]f32, bool) {
    prop := unreal.property_find(p, list, name)
    if prop == nil {return nil, true}
    view, err := unreal.property_array(p, prop)
    if err.code != .None {return nil, false}
    if int(view.count) > CLOTH_PROXY_MAX_VERTICES {return nil, false}
    if view.count == 0 {return nil, true}
    bytes, berr := unreal.span_bytes(p, view.data)
    if berr.code != .None || len(bytes) != int(view.count) * 12 {return nil, false}
    out := make([][3]f32, int(view.count), allocator)
    for i in 0 ..< int(view.count) {
        x, xok := le_f32(bytes, i * 12)
        y, yok := le_f32(bytes, i * 12 + 4)
        z, zok := le_f32(bytes, i * 12 + 8)
        if !xok || !yok || !zok {return nil, false}
        out[i] = cooked.unreal_position_to_mirai({x, y, z}) if convert_pos else cooked.unreal_direction_to_mirai({x, y, z})
    }
    return out, true
}

@(private="file")
u32_array_read :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, allocator: mem.Allocator) -> ([]u32, bool) {
    prop := unreal.property_find(p, list, name)
    if prop == nil {return nil, false}
    view, err := unreal.property_array(p, prop)
    if err.code != .None || view.count == 0 || int(view.count) > CLOTH_PROXY_MAX_INDICES {return nil, false}
    bytes, berr := unreal.span_bytes(p, view.data)
    if berr.code != .None || len(bytes) != int(view.count) * 4 {return nil, false}
    out := make([]u32, int(view.count), allocator)
    for i in 0 ..< int(view.count) {
        v, vok := le_u32(bytes, i * 4)
        if !vok {return nil, false}
        out[i] = v
    }
    return out, true
}

@(private="file")
f32_array_read :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, scale: f32, allocator: mem.Allocator) -> ([]f32, bool) {
    prop := unreal.property_find(p, list, name)
    if prop == nil {return nil, true}
    view, err := unreal.property_array(p, prop)
    if err.code != .None || int(view.count) > CLOTH_PROXY_MAX_VERTICES {return nil, false}
    if view.count == 0 {return nil, true}
    bytes, berr := unreal.span_bytes(p, view.data)
    if berr.code != .None || len(bytes) != int(view.count) * 4 {return nil, false}
    out := make([]f32, int(view.count), allocator)
    for i in 0 ..< int(view.count) {
        v, vok := le_f32(bytes, i * 4)
        if !vok {return nil, false}
        out[i] = v * scale
    }
    return out, true
}

@(private="file")
i32_array_read :: proc(p: ^unreal.Package, list: ^unreal.Property_List, name: string, allocator: mem.Allocator) -> ([]i32, bool) {
    prop := unreal.property_find(p, list, name)
    if prop == nil {return nil, true}
    view, err := unreal.property_array(p, prop)
    if err.code != .None || int(view.count) > 65536 {return nil, false}
    if view.count == 0 {return nil, true}
    bytes, berr := unreal.span_bytes(p, view.data)
    if berr.code != .None || len(bytes) != int(view.count) * 4 {return nil, false}
    out := make([]i32, int(view.count), allocator)
    for i in 0 ..< int(view.count) {
        v, vok := le_i32(bytes, i * 4)
        if !vok {return nil, false}
        out[i] = v
    }
    return out, true
}

@(private="file")
bone_data_read :: proc(
    p: ^unreal.Package,
    pm: ^unreal.Property_List,
    vertex_count: int,
    used_bone_indices: []i32,
    reference_bone_index: int,
    allocator: mem.Allocator,
) -> ([]Cloth_Bone_Influence, bool) {
    prop := unreal.property_find(p, pm, "BoneData")
    if prop == nil {return nil, true}
    view, verr := unreal.property_array(p, prop)
    if verr.code != .None || view.count == 0 {return nil, verr.code == .None}
    if int(view.count) != vertex_count {return nil, false}
    arr, serr := unreal.array_tagged_structs(p, view, true, context.temp_allocator)
    if serr.code != .None {return nil, false}
    defer unreal.struct_array_destroy(&arr)

    out := make([]Cloth_Bone_Influence, vertex_count, allocator)
    for &st, vi in arr.items {
        num_inf := clamp(int(prop_f32(p, &st, "NumInfluences", 0)), 0, 12)
        raw_idx: [12]u16
        raw_w: [12]f32
        max_seen := 0
        for &field in st.items {
            fname := unreal.name_plain(p, field.name)
            ai := int(field.array_index)
            if ai < 0 || ai >= 12 {continue}
            switch fname {
            case "BoneIndices":
                v, err := unreal.property_value(p, &field)
                defer unreal.value_destroy(&v)
                if err.code != .None {continue}
                #partial switch v.kind {
                case .Unsigned:
                    if v.unsigned <= u64(max(u16)) {raw_idx[ai] = u16(v.unsigned); max_seen = max(max_seen, ai + 1)}
                case .Signed:
                    if v.signed >= 0 && v.signed <= i64(max(u16)) {raw_idx[ai] = u16(v.signed); max_seen = max(max_seen, ai + 1)}
                }
            case "BoneWeights":
                v, err := unreal.property_value(p, &field)
                defer unreal.value_destroy(&v)
                if err.code != .None {continue}
                if v.kind == .Real && finite_f32(f32(v.real)) && v.real > 0 {
                    raw_w[ai] = f32(v.real)
                    max_seen = max(max_seen, ai + 1)
                }
            }
        }
        cnt := num_inf if num_inf > 0 else max_seen
        out[vi] = cloth_normalize_influences(raw_idx[:cnt], raw_w[:cnt], used_bone_indices, reference_bone_index)
    }
    return out, true
}

// Reads bone-local sphere and capsule (including tapered) colliders from an uncooked PhysicsAsset export.
uncooked_physics_asset_colliders :: proc(
    p: ^unreal.Package,
    pa_export: int,
    friction: f32,
    allocator := context.allocator,
) -> ([]Cloth_Collider_Source, bool) {
    if pa_export < 0 || pa_export >= len(p.exports) {return nil, false}
    props, err := unreal.export_properties(p, pa_export, true, context.temp_allocator)
    if err.code != .None {return nil, false}
    defer unreal.properties_destroy(&props)
    setups_prop := unreal.property_find(p, &props, "SkeletalBodySetups")
    if setups_prop == nil {return nil, true}
    view, verr := unreal.property_array(p, setups_prop)
    if verr.code != .None {return nil, false}
    refs, rerr := unreal.array_object_refs(p, view, context.temp_allocator)
    if rerr.code != .None {return nil, false}

    out := make([dynamic]Cloth_Collider_Source, 0, len(refs), allocator)
    for ref in refs {
        if ref <= 0 || int(ref) > len(p.exports) {continue}
        bprops, berr := unreal.export_properties(p, int(ref) - 1, true, context.temp_allocator)
        if berr.code != .None {continue}
        bone := ""
        if bn := unreal.property_find(p, &bprops, "BoneName"); bn != nil {
            if bv, bverr := unreal.property_value(p, bn); bverr.code == .None && bv.kind == .Name {
                bone = unreal.name_plain(p, bv.name)
            }
        }
        unreal.properties_destroy(&bprops)
        if bone == "" || bone == "None" {continue}
        body, body_err := umesh.body_read(p, ref, context.temp_allocator)
        if body_err.code != .None {continue}
        for shape in body.shapes {
            #partial switch shape.kind {
            case .Sphere:
                c := cooked.unreal_position_to_mirai(shape.center)
                r := shape.size.x * cooked.UNREAL_TO_MIRAI_SCALE
                if !(r > 0) {continue}
                append(&out, Cloth_Collider_Source{
                    bone     = strings.clone(bone, allocator),
                    kind     = .Sphere,
                    point_a  = c,
                    point_b  = c,
                    radius   = r,
                    radius_b = r,
                    friction = clamp(friction, 0, 1),
                })
            case .Capsule:
                axis := mm.quat_rotate(shape.rotation, [3]f32{0, 0, 1})
                pa_ue := shape.center - axis * shape.size.y
                pb_ue := shape.center + axis * shape.size.y
                ra := shape.size.x * cooked.UNREAL_TO_MIRAI_SCALE
                rb := (shape.size.z if shape.size.z > 0 else shape.size.x) * cooked.UNREAL_TO_MIRAI_SCALE
                if ra < 0 || rb < 0 || !(max(ra, rb) > 0) {continue}
                append(&out, Cloth_Collider_Source{
                    bone     = strings.clone(bone, allocator),
                    kind     = .Capsule,
                    point_a  = cooked.unreal_position_to_mirai(pa_ue),
                    point_b  = cooked.unreal_position_to_mirai(pb_ue),
                    radius   = ra,
                    radius_b = rb,
                    friction = clamp(friction, 0, 1),
                })
            }
        }
    }
    return out[:], true
}

// Reads one uncooked UClothingAssetCommon export into a Mirai-space Cloth_Source.
uncooked_cloth_asset_read :: proc(
    p: ^unreal.Package,
    cloth_export: int,
    fallback_phys_ref: unreal.Object_Ref = 0,
    lib: ^material.Library = nil,
    allocator := context.allocator,
) -> (src: Cloth_Source, ok: bool) {
    if p == nil || cloth_export < 0 || cloth_export >= len(p.exports) {return {}, false}
    props, err := unreal.export_properties(p, cloth_export, true, context.temp_allocator)
    if err.code != .None {return {}, false}
    defer unreal.properties_destroy(&props)

    src.name = strings.clone(unreal.name_plain(p, p.exports[cloth_export].object_name), allocator)
    src.config = CLOTH_CONFIG_SOURCE_DEFAULT
    src.reference_bone_index = max(int(prop_f32(p, &props, "ReferenceBoneIndex", 0)), 0)

    if ubn_prop := unreal.property_find(p, &props, "UsedBoneNames"); ubn_prop != nil {
        if ubn_view, verr := unreal.property_array(p, ubn_prop); verr.code == .None && ubn_view.count > 0 && ubn_view.count <= 65536 {
            if refs, nerr := unreal.array_names(p, ubn_view, context.temp_allocator); nerr.code == .None {
                src.used_bone_names = make([]string, len(refs), allocator)
                for nr, i in refs {src.used_bone_names[i] = strings.clone(unreal.name_plain(p, nr), allocator)}
            }
        }
    }
    if ubi, ubi_ok := i32_array_read(p, &props, "UsedBoneIndices", allocator); ubi_ok {
        src.used_bone_indices = ubi
    }

    if cfg_prop := unreal.property_find(p, &props, "ClothConfigs"); cfg_prop != nil {
        if bytes, berr := unreal.span_bytes(p, cfg_prop.data); berr.code == .None && len(bytes) >= 8 {
            removed, rok := le_i32(bytes, 0)
            at := 4
            if rok && removed >= 0 && at + int(removed) * 8 + 4 <= len(bytes) {
                at += int(removed) * 8
                count, cok := le_i32(bytes, at)
                at += 4
                if cok && count > 0 && count <= 64 {
                    for _ in 0 ..< int(count) {
                        if at + 12 > len(bytes) {break}
                        obj_i32, ook := le_i32(bytes, at + 8)
                        at += 12
                        if ook && obj_i32 > 0 {
                            config_apply_export(p, unreal.Object_Ref(obj_i32), &src.config)
                        }
                    }
                }
            }
        }
    }

    lod_prop := unreal.property_find(p, &props, "LodData")
    if lod_prop == nil {return {}, false}
    lod_view, lerr := unreal.property_array(p, lod_prop)
    if lerr.code != .None || lod_view.count == 0 {return {}, false}

    lod0, lod0_err := unreal.properties_open(p, lod_view.data, false, context.temp_allocator)
    if lod0_err.code != .None {return {}, false}
    defer unreal.properties_destroy(&lod0)

    pm_prop := unreal.property_find(p, &lod0, "PhysicalMeshData")
    if pm_prop == nil {return {}, false}
    pm, pm_err := unreal.property_tagged_struct(p, pm_prop, true, context.temp_allocator)
    if pm_err.code != .None {return {}, false}
    defer unreal.properties_destroy(&pm)

    verts, vok := vec3f_array_read(p, &pm, "Vertices", true, allocator)
    if !vok || len(verts) == 0 {return {}, false}
    norms, nok := vec3f_array_read(p, &pm, "Normals", false, allocator)
    if !nok {return {}, false}
    indices, iok := u32_array_read(p, &pm, "Indices", allocator)
    if !iok || len(indices) < 3 || len(indices) % 3 != 0 {return {}, false}
    for idx in indices {
        if int(idx) >= len(verts) {return {}, false}
    }
    src.vertices = verts
    src.normals = norms
    src.indices = indices

    if bd, bd_ok := bone_data_read(p, &pm, len(verts), src.used_bone_indices, src.reference_bone_index, allocator); bd_ok {
        src.bone_data = bd
    }

    if wm_prop := unreal.property_find(p, &pm, "WeightMaps"); wm_prop != nil {
        if bytes, berr := unreal.span_bytes(p, wm_prop.data); berr.code == .None && len(bytes) >= 8 {
            removed, rok := le_i32(bytes, 0)
            at := 4
            if rok && removed >= 0 && at + int(removed) * 4 + 4 <= len(bytes) {
                at += int(removed) * 4
                count, cok := le_i32(bytes, at)
                at += 4
                if cok && count > 0 && count <= 64 {
                    for _ in 0 ..< int(count) {
                        if at + 4 > len(bytes) {break}
                        target, tok := le_u32(bytes, at)
                        at += 4
                        if !tok {break}
                        span := unreal.Span{wm_prop.data.offset + i64(at), wm_prop.data.size - i64(at)}
                        pwm, perr := unreal.properties_open(p, span, false, context.temp_allocator)
                        if perr.code != .None {break}
                        at += int(pwm.source.size)
                        scale: f32 = target == 4 ? 1.0 : cooked.UNREAL_TO_MIRAI_SCALE
                        vals, val_ok := f32_array_read(p, &pwm, "Values", scale, allocator)
                        unreal.properties_destroy(&pwm)
                        if !val_ok || len(vals) != len(verts) {continue}
                        switch target {
                        case 1: src.max_distance_m = vals
                        case 2: src.backstop_distance_m = vals
                        case 3: src.backstop_radius_m = vals
                        case 4: src.anim_drive_stiffness = vals
                        }
                    }
                }
            }
        }
    }

    phys_ref := prop_object_ref(p, &props, "PhysicsAsset")
    if phys_ref == 0 {phys_ref = fallback_phys_ref}
    if phys_ref > 0 && int(phys_ref) <= len(p.exports) {
        cols, _ := uncooked_physics_asset_colliders(p, int(phys_ref) - 1, src.config.friction, allocator)
        src.colliders = cols
    } else if phys_ref < 0 && lib != nil {
        if path, perr := unreal.reference_path(p, phys_ref, context.temp_allocator); perr.code == .None && path != "" {
            if obj, found := material.object_find(lib, path); found {
                cols, _ := uncooked_physics_asset_colliders(&obj.pkg.p, obj.export, src.config.friction, allocator)
                src.colliders = cols
            }
        }
    }
    return src, true
}
