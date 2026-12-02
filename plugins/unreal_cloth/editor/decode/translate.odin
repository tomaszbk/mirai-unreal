package unreal_cloth_decode

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"
import mcloth "plugins:cloth/runtime"

// Shared cloth translation into native Mirai assets and components:
// builds a single-sheet simulation proxy .mesh (4 normalized per-vertex weight
// maps packed into RGBA vertex colors plus skeleton skinning influences), a
// Cloth component with SI physical parameters, and proximity-selected
// bone-local Cloth_Colliders resolved against the target skeleton.

CLOTH_PROXY_MAX_VERTICES :: 1 << 18
CLOTH_PROXY_MAX_INDICES :: 1 << 20
CLOTH_MAX_BONE_INFLUENCES :: len(asset.Skin_Vertex{}.weights)

// Reference cloth surface density (matches Mirai Cloth default, kg/m^2) and 60 Hz
// calibration rate used when converting per-frame PBD stiffness/damping into SI
// XPBD stretch (m/N) / dihedral bend (1/(N m)) compliance and exponential rates (1/s).
CLOTH_REF_AREA_DENSITY_KG_M2 :: mcloth.CLOTH_DEFAULT.density
CLOTH_REF_FRAME_HZ :: f32(60.0)
CLOTH_DEFAULT_VERTEX_AREA_M2 :: f32(0.0025)

// Up to 8 normalized skeleton skinning influences for one proxy vertex.
Cloth_Bone_Influence :: struct {
    count:   u8,
    indices: [CLOTH_MAX_BONE_INFLUENCES]u16,
    weights: [CLOTH_MAX_BONE_INFLUENCES]f32,
}

// Per-channel normalization scales for the 4 RGBA proxy weight maps.
Cloth_Map_Scales :: struct {
    max_distance_m:      f32, // R channel scale (metres)
    backstop_distance_m: f32, // G channel scale (metres; effective after legacy subtraction)
    backstop_radius_m:   f32, // B channel scale (metres)
    anim_drive:          f32, // A channel scale ([0..1])
    fixed_count:         int, // vertices pinned by R == 0
}

Cloth_Config_Source :: struct {
    edge_stiffness:            f32,    // [0..1] PBD stretch stiffness
    bend_stiffness:            f32,    // [0..1] PBD bending stiffness
    tether_stiffness:          f32,    // [0..1] geodesic tether stiffness
    tether_scale:              f32,    // dimensionless tether length multiplier
    damping:                   f32,    // [0..1) per-60Hz-frame global velocity damping fraction
    local_damping:             f32,    // [0..1) per-60Hz-frame local velocity damping fraction
    drag:                      f32,    // dimensionless aerodynamic drag coefficient Cd
    lift:                      f32,    // dimensionless aerodynamic lift coefficient Cl
    gravity_scale:             f32,    // dimensionless gravity multiplier
    use_gravity_override:      bool,
    gravity:                   [3]f32, // Mirai metres/s^2
    anim_drive_stiffness:      f32,    // [0..1) per-60Hz-frame anim-drive low stiffness
    anim_drive_stiffness_high: f32,    // [0..1) per-60Hz-frame anim-drive high stiffness (weighted)
    collision_thickness_m:     f32,    // metres
    friction:                  f32,    // [0..1]
    inertia_scale:             f32,    // [0..1]
    use_legacy_backstop:       bool,
    subdivision_count:         int,
}

CLOTH_CONFIG_SOURCE_DEFAULT :: Cloth_Config_Source{
    edge_stiffness            = 1.0,
    bend_stiffness            = 1.0,
    tether_stiffness          = 1.0,
    tether_scale              = 1.0,
    damping                   = 0.01,
    local_damping             = 0.0,
    drag                      = 0.035,
    lift                      = 0.035,
    gravity_scale             = 1.0,
    use_gravity_override      = false,
    gravity                   = {0, -9.80665, 0},
    anim_drive_stiffness      = 0.0,
    anim_drive_stiffness_high = 0.0,
    collision_thickness_m     = 0.01,
    friction                  = 0.8,
    inertia_scale             = 0.75,
    use_legacy_backstop       = false,
    subdivision_count         = 1,
}

Cloth_Collider_Source :: struct {
    bone:     string,
    kind:     mcloth.Cloth_Collider_Kind,
    point_a:  [3]f32, // Mirai metres, bone-local (sphere center or capsule start)
    point_b:  [3]f32, // Mirai metres, bone-local (sphere center or capsule end)
    radius:   f32,    // metres (at point_a)
    radius_b: f32,    // metres (at point_b; <= 0 means uniform radius)
    friction: f32,    // [0..1]
}

// Single-sheet cloth description already converted into Mirai right-handed
// (+Y up, -Z forward, +X right) metres.
Cloth_Source :: struct {
    name:                 string,
    vertices:             [][3]f32,
    normals:              [][3]f32, // optional; recomputed from triangles when empty
    indices:              []u32,
    max_distance_m:       []f32,    // metres; 0 = pinned
    backstop_distance_m:  []f32,    // metres (optional)
    backstop_radius_m:    []f32,    // metres (optional)
    anim_drive_stiffness: []f32,    // [0..1] (optional)
    bone_data:            []Cloth_Bone_Influence, // optional per-vertex skeleton influences
    used_bone_names:      []string,
    used_bone_indices:    []i32,
    reference_bone_index: int,
    config:               Cloth_Config_Source,
    colliders:            []Cloth_Collider_Source,
}

@(private)
finite3 :: proc "contextless" (v: [3]f32) -> bool {
    return !math.is_nan(v[0]) && !math.is_inf(v[0]) &&
        !math.is_nan(v[1]) && !math.is_inf(v[1]) &&
        !math.is_nan(v[2]) && !math.is_inf(v[2])
}

@(private)
finite_f32 :: proc "contextless" (v: f32) -> bool {
    return !math.is_nan(v) && !math.is_inf(v)
}

@(private)
quantize_channel :: proc "contextless" (val, scale: f32) -> u8 {
    if !finite_f32(val) || val <= 0 || !(scale > 0) {return 0}
    return u8(clamp(int(math.round(f64(val) / f64(scale) * 255.0)), 1, 255))
}

// Resolves raw bone indices/weights into sorted, deduplicated, normalized
// skeleton influences (up to CLOTH_MAX_BONE_INFLUENCES). Maps raw indices
// through `used_bone_indices` when non-empty.
cloth_normalize_influences :: proc(
    raw_indices: []u16,
    raw_weights: []f32,
    used_bone_indices: []i32 = nil,
    reference_bone_index: int = 0,
) -> (out: Cloth_Bone_Influence) {
    Pair :: struct {bone: u16, weight: f32}
    pairs: [16]Pair
    fallback := u16(clamp(reference_bone_index, 0, int(max(u16))))
    limit := min(len(raw_indices), len(raw_weights))
    n := 0
    for k in 0 ..< limit {
        w := raw_weights[k]
        if !finite_f32(w) || !(w > 0) {continue}
        raw := int(raw_indices[k])
        bone := u16(raw)
        if len(used_bone_indices) > 0 {
            if raw >= 0 && raw < len(used_bone_indices) && used_bone_indices[raw] >= 0 && used_bone_indices[raw] <= i32(max(u16)) {
                bone = u16(used_bone_indices[raw])
            } else {
                bone = fallback
            }
        }
        merged := false
        for &p in pairs[:n] {
            if p.bone == bone {
                p.weight += w
                merged = true
                break
            }
        }
        if !merged && n < len(pairs) {
            pairs[n] = {bone, w}
            n += 1
        }
    }
    if n == 0 {
        out.indices[0] = fallback
        out.weights[0] = 1
        out.count = 1
        return out
    }
    slice.stable_sort_by(pairs[:n], proc(a, b: Pair) -> bool {
        if a.weight != b.weight {return a.weight > b.weight}
        return a.bone < b.bone
    })
    kept := min(n, CLOTH_MAX_BONE_INFLUENCES)
    total: f32
    for p in pairs[:kept] {total += p.weight}
    if !(total > 0) {
        out.indices[0] = fallback
        out.weights[0] = 1
        out.count = 1
        return out
    }
    for p, k in pairs[:kept] {
        out.indices[k] = p.bone
        out.weights[k] = p.weight / total
    }
    out.count = u8(kept)
    return out
}

// Effective per-vertex animation drive stiffness in [0..1]:
// Low + w * (High - Low) when a map exists, else constant Low.
@(private)
cloth_vertex_anim_drive :: proc "contextless" (cfg: Cloth_Config_Source, map_vals: []f32, index: int) -> f32 {
    low := clamp(cfg.anim_drive_stiffness, 0, 1) if finite_f32(cfg.anim_drive_stiffness) else 0
    if len(map_vals) == 0 {return low}
    high := clamp(cfg.anim_drive_stiffness_high, 0, 1) if finite_f32(cfg.anim_drive_stiffness_high) else 0
    if !(high > 0) {high = low}
    w := clamp(map_vals[index], 0, 1) if (index < len(map_vals) && finite_f32(map_vals[index])) else 0
    return clamp(low + w * (high - low), 0, 1)
}

// Computes exact per-channel normalization scales for all 4 per-vertex maps
// without averaging or dropping per-vertex variation.
cloth_source_map_scales :: proc(src: ^Cloth_Source) -> (scales: Cloth_Map_Scales) {
    if src == nil || len(src.vertices) == 0 {return}
    nv := len(src.vertices)
    if len(src.max_distance_m) == nv {
        for d in src.max_distance_m {
            if finite_f32(d) && d > scales.max_distance_m {scales.max_distance_m = d}
        }
        for d in src.max_distance_m {
            if !finite_f32(d) || d <= 0 || scales.max_distance_m <= 0 {scales.fixed_count += 1}
        }
    }
    has_br := len(src.backstop_radius_m) == nv
    if has_br {
        for r in src.backstop_radius_m {
            if finite_f32(r) && r > scales.backstop_radius_m {scales.backstop_radius_m = r}
        }
    }
    if len(src.backstop_distance_m) == nv {
        for d, i in src.backstop_distance_m {
            if !finite_f32(d) {continue}
            eff := d
            if src.config.use_legacy_backstop && has_br && finite_f32(src.backstop_radius_m[i]) && src.backstop_radius_m[i] > 0 {
                eff -= src.backstop_radius_m[i]
            }
            if eff > scales.backstop_distance_m {scales.backstop_distance_m = eff}
        }
    }
    ad_slice := src.anim_drive_stiffness if len(src.anim_drive_stiffness) == nv else nil
    for i in 0 ..< nv {
        d := cloth_vertex_anim_drive(src.config, ad_slice, i)
        if d > scales.anim_drive {scales.anim_drive = d}
    }
    return scales
}

// Maximum finite positive MaxDistance across the proxy vertices (metres).
cloth_source_max_distance :: proc(src: ^Cloth_Source) -> (max_d: f32, fixed_count: int) {
    scales := cloth_source_map_scales(src)
    return scales.max_distance_m, scales.fixed_count
}

// Ensures right-handed outward CCW triangle winding matching `normals`.
// Left-handed CW source triangles transformed by a det = -1 reflection already
// yield cross(p1 - p0, p2 - p0) aligned with converted outward normals;
// inverted triangles are flipped to [i0, i2, i1].
cloth_orient_proxy_indices :: proc(
    positions: [][3]f32,
    normals: [][3]f32,
    indices: []u32,
    allocator: mem.Allocator,
) -> (out: []u32, flipped: bool) {
    out = make([]u32, len(indices), allocator)
    copy(out, indices)
    if len(normals) != len(positions) || len(indices) < 3 {return out, false}
    agree: f64
    for t := 0; t + 2 < len(out); t += 3 {
        i0, i1, i2 := out[t], out[t + 1], out[t + 2]
        gn := linalg.cross(positions[i1] - positions[i0], positions[i2] - positions[i0])
        vn := normals[i0] + normals[i1] + normals[i2]
        agree += f64(gn.x) * f64(vn.x) + f64(gn.y) * f64(vn.y) + f64(gn.z) * f64(vn.z)
    }
    if agree < 0 {
        for t := 0; t + 2 < len(out); t += 3 {
            out[t + 1], out[t + 2] = out[t + 2], out[t + 1]
        }
        return out, true
    }
    return out, false
}

@(private)
compute_proxy_normals :: proc(positions: [][3]f32, indices: []u32, allocator: mem.Allocator) -> [][3]f32 {
    norms := make([][3]f32, len(positions), allocator)
    for t := 0; t + 2 < len(indices); t += 3 {
        i0, i1, i2 := indices[t], indices[t + 1], indices[t + 2]
        n := linalg.cross(positions[i1] - positions[i0], positions[i2] - positions[i0])
        norms[i0] += n
        norms[i1] += n
        norms[i2] += n
    }
    for &n in norms {
        l := linalg.length(n)
        n = n / l if l > 1e-6 else {0, 1, 0}
    }
    return norms
}

@(private)
tangent_for_normal :: proc "contextless" (n: [3]f32) -> [3]f32 {
    ref := [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}
    t := linalg.cross(ref, n)
    l := linalg.length(t)
    return t / l if l > 1e-6 else {1, 0, 0}
}

// Builds a native Mirai .mesh binary for the single-sheet simulation proxy:
// - 4 per-vertex weight maps packed into RGBA8 vertex colors (Mesh_Flags.Has_Colors):
//     R = MaxDistance / max_distance_m         (0 = pinned, 1..255 = free)
//     G = BackstopDistance / backstop_distance_m
//     B = BackstopRadius / backstop_radius_m
//     A = AnimDrive / anim_drive
// - Outward right-handed CCW triangle winding matching vertex normals.
// - Full skeleton skinning (Mesh_Flags.Skinned, Skin_Vertex, Rig_Joint) when
//   `src.bone_data` is present.
cloth_proxy_mesh_bytes :: proc(
    src: ^Cloth_Source,
    proxy_id: base.Asset_Id,
    import_info: ^asset.Import_Info = nil,
    allocator := context.allocator,
    skeleton_id: base.Asset_Id = {},
    joints: []asset.Rig_Joint = nil,
) -> (bytes: []u8, max_distance_m: f32, err: asset.Error) {
    if src == nil || len(src.vertices) == 0 || len(src.vertices) > CLOTH_PROXY_MAX_VERTICES {return nil, 0, .Invalid}
    if len(src.indices) < 3 || len(src.indices) % 3 != 0 || len(src.indices) > CLOTH_PROXY_MAX_INDICES {return nil, 0, .Invalid}
    nv := len(src.vertices)
    for v in src.vertices {
        if !finite3(v) {return nil, 0, .Invalid}
    }
    for idx in src.indices {
        if int(idx) >= nv {return nil, 0, .Invalid}
    }

    has_norms := len(src.normals) == nv
    norms: [][3]f32
    if has_norms {
        clean := make([][3]f32, nv, context.temp_allocator)
        any_valid := false
        for n, i in src.normals {
            if finite3(n) {
                l := linalg.length(n)
                if l > 1e-6 {
                    clean[i] = n / l
                    any_valid = true
                    continue
                }
            }
            clean[i] = {0, 1, 0}
        }
        has_norms = any_valid
        norms = clean
    }

    oriented_idx: []u32
    if has_norms {
        oriented_idx, _ = cloth_orient_proxy_indices(src.vertices, norms, src.indices, context.temp_allocator)
    } else {
        oriented_idx = src.indices
        norms = compute_proxy_normals(src.vertices, oriented_idx, context.temp_allocator)
    }

    scales := cloth_source_map_scales(src)
    has_md := len(src.max_distance_m) == nv
    has_bd := len(src.backstop_distance_m) == nv
    has_br := len(src.backstop_radius_m) == nv
    has_ad := len(src.anim_drive_stiffness) == nv

    verts := make([]asset.Vertex, nv, context.temp_allocator)
    for pos, i in src.vertices {
        n := norms[i]
        t := tangent_for_normal(n)
        r_byte: u8 = quantize_channel(src.max_distance_m[i], scales.max_distance_m) if has_md else 255
        g_byte: u8 = 0
        if has_bd && scales.backstop_distance_m > 0 {
            eff := src.backstop_distance_m[i]
            if finite_f32(eff) {
                if src.config.use_legacy_backstop && has_br && finite_f32(src.backstop_radius_m[i]) && src.backstop_radius_m[i] > 0 {
                    eff -= src.backstop_radius_m[i]
                }
                g_byte = quantize_channel(eff, scales.backstop_distance_m)
            }
        }
        b_byte: u8 = quantize_channel(src.backstop_radius_m[i], scales.backstop_radius_m) if (has_br && scales.backstop_radius_m > 0) else 0
        ad_slice := src.anim_drive_stiffness if has_ad else nil
        eff_ad := cloth_vertex_anim_drive(src.config, ad_slice, i)
        a_byte: u8 = quantize_channel(eff_ad, scales.anim_drive) if scales.anim_drive > 0 else 0
        col := u32(r_byte) | (u32(g_byte) << 8) | (u32(b_byte) << 16) | (u32(a_byte) << 24)
        verts[i] = {
            position = pos,
            normal   = mm.normal_pack(n),
            tangent  = mm.tangent_pack(t, 1),
            color    = col,
            material = 0,
        }
    }

    skin_verts: []asset.Skin_Vertex
    mesh_joints: []asset.Rig_Joint
    skel_id: base.Asset_Id
    flags := asset.Mesh_Flags{.Has_Colors}
    if len(src.bone_data) == nv && skeleton_id != {} {
        skin_verts = make([]asset.Skin_Vertex, nv, context.temp_allocator)
        max_joint := 0
        for bd, i in src.bone_data {
            w: [CLOTH_MAX_BONE_INFLUENCES]f32
            j: [CLOTH_MAX_BONE_INFLUENCES]u16
            lim := min(int(bd.count), CLOTH_MAX_BONE_INFLUENCES)
            for k in 0 ..< lim {
                if finite_f32(bd.weights[k]) && bd.weights[k] > 0 {
                    j[k] = bd.indices[k]
                    w[k] = bd.weights[k]
                }
            }
            q := asset.skin_weights_quantize(w)
            for k in 0 ..< CLOTH_MAX_BONE_INFLUENCES {
                if q[k] == 0 {
                    j[k] = 0
                } else {
                    if int(j[k]) >= asset.SKELETON_MAX_BONES {return nil, 0, .Invalid}
                    if int(j[k]) > max_joint {max_joint = int(j[k])}
                }
            }
            skin_verts[i] = {joints = j, weights = q}
        }
        need_joints := max(max_joint + 1, 1)
        if len(joints) > 0 {
            if len(joints) < need_joints {return nil, 0, .Invalid}
            mesh_joints = joints
        } else {
            mesh_joints = make([]asset.Rig_Joint, need_joints, context.temp_allocator)
            for idx in 0 ..< need_joints {
                mesh_joints[idx] = {node = u32(idx), inverse_bind = mm.Mat4(1)}
            }
        }
        skel_id = skeleton_id
        flags += {.Skinned}
    }

    geom: asset.Mesh_Geometry
    if !asset.mesh_build({vertices = verts, skin = skin_verts, flags = flags}, oriented_idx, &geom, context.temp_allocator) {
        return nil, 0, .Invalid
    }
    defer asset.mesh_geometry_delete(&geom, context.temp_allocator)

    slot := asset.Material_Slot{id = 1}
    asset.text_set(slot.label[:], src.name != "" ? src.name : "ClothProxy")
    slots := [1]asset.Material_Slot{slot}

    types: asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)

    doc: asset.Document
    err = asset.mesh_document(&doc, &types, {
        id       = proxy_id,
        geometry = geom,
        slots    = slots[:],
        joints   = mesh_joints,
        skeleton = skel_id,
        source   = import_info,
    }, allocator)
    if err != .None {return nil, 0, err}
    defer asset.document_destroy(&doc)

    bytes, err = asset.document_bytes(&doc, allocator)
    if err != .None {return nil, 0, err}
    return bytes, scales.max_distance_m, .None
}

// Average per-vertex Voronoi area (m^2) of the cloth proxy.
@(private)
cloth_average_vertex_area :: proc(src: ^Cloth_Source) -> f32 {
    if src == nil || len(src.vertices) == 0 || len(src.indices) < 3 {
        return CLOTH_DEFAULT_VERTEX_AREA_M2
    }
    area: f64
    nv := len(src.vertices)
    for t := 0; t + 2 < len(src.indices); t += 3 {
        i0, i1, i2 := int(src.indices[t]), int(src.indices[t + 1]), int(src.indices[t + 2])
        if i0 >= nv || i1 >= nv || i2 >= nv {continue}
        c := linalg.cross(src.vertices[i1] - src.vertices[i0], src.vertices[i2] - src.vertices[i0])
        a := 0.5 * f64(linalg.length(c))
        if !math.is_nan(a) && !math.is_inf(a) {area += a}
    }
    if !(area > 1e-6) {return CLOTH_DEFAULT_VERTEX_AREA_M2}
    return clamp(f32(area / f64(nv)), f32(1e-5), f32(1.0))
}

// Converts a per-60Hz-frame fractional attenuation/blend d in [0..1) into the
// equivalent continuous exponential rate gamma (1/s) satisfying:
//   exp(-gamma * dt) == (1 - d)^(60 * dt)  =>  gamma = -60 * ln(1 - d).
cloth_frame_fraction_to_rate :: proc "contextless" (fraction: f32) -> f32 {
    if !finite_f32(fraction) || !(fraction > 0) {return 0}
    d := clamp(f64(fraction), 0.0, 0.99)
    return f32(-f64(CLOTH_REF_FRAME_HZ) * math.ln(1.0 - d))
}

// Exponential stiffness curve mapping UI/config slider [0..1] to effective
// per-step PBD stiffness: (1000^k - 1) / 999 (0 -> 0, 1 -> 1).
cloth_stiffness_curve :: proc "contextless" (stiffness: f32) -> f64 {
    if !finite_f32(stiffness) || !(stiffness > 0) {return 0}
    k := clamp(f64(stiffness), 0.0, 1.0)
    if k >= 1.0 {return 1.0}
    return (math.pow(1000.0, k) - 1.0) / 999.0
}

// Converts a dimensionless PBD stretch stiffness k in [0..1] into Mirai XPBD
// stretch compliance (m/N = s^2/kg) for average vertex area A_v (m^2), surface
// density rho (kg/m^2), and substep sub_dt (s). Applies the exponential
// stiffness curve before solving k_eff = w_sum / (w_sum + alpha * scale):
//   compliance = ((1 - k_eff) / k_eff) * (sqrt(3) / (rho * A_v)) * sub_dt^2.
cloth_pbd_stretch_to_compliance :: proc "contextless" (
    stiffness: f32,
    avg_area_m2: f32,
    density_kg_m2: f32,
    sub_dt: f32,
    max_compliance: f32,
) -> f32 {
    k := cloth_stiffness_curve(stiffness)
    if !(k > 0) {return max_compliance}
    if k >= 1.0 {return 0}
    m0 := max(f64(density_kg_m2) * f64(avg_area_m2), 1e-5)
    dt := max(f64(sub_dt), 1e-5)
    alpha := ((1.0 - k) / k) * (math.SQRT_THREE / m0) * dt * dt
    return f32(clamp(alpha, 0.0, f64(max_compliance)))
}

// Converts a dimensionless PBD bending stiffness k in [0..1] into Mirai XPBD
// dihedral plate compliance (1/(N m) = s^2/(kg m^2)) for average vertex area
// A_v (m^2), surface density rho (kg/m^2), and substep sub_dt (s).
// For an equilateral triangle pair of edge L (edge_area = sqrt(3)/2 * L^2 ~= A_v),
// sum w_i |grad_i|^2 ~= (1 / m0) * (16 / (3 * L^2)) and scale = edge_area / L^2:
//   compliance = ((1 - k_eff) / k_eff) * (16 / (3 * rho * A_v^2)) * sub_dt^2.
cloth_pbd_bend_to_compliance :: proc "contextless" (
    stiffness: f32,
    avg_area_m2: f32,
    density_kg_m2: f32,
    sub_dt: f32,
    max_compliance: f32,
) -> f32 {
    k := cloth_stiffness_curve(stiffness)
    if !(k > 0) {return max_compliance}
    if k >= 1.0 {return 0}
    a := max(f64(avg_area_m2), 1e-5)
    rho := max(f64(density_kg_m2), 0.01)
    dt := max(f64(sub_dt), 1e-5)
    alpha := ((1.0 - k) / k) * (16.0 / (3.0 * rho * a * a)) * dt * dt
    return f32(clamp(alpha, 0.0, f64(max_compliance)))
}

// Translates a Cloth_Source and its proxy Asset_Id into a native Mirai Cloth
// component with SI physical parameters and exact per-channel weight scales.
cloth_component_from_source :: proc(src: ^Cloth_Source, proxy_id: base.Asset_Id) -> mcloth.Cloth {
    out := mcloth.CLOTH_DEFAULT
    out.proxy = proxy_id
    if src == nil {return out}

    scales := cloth_source_map_scales(src)
    nv := len(src.vertices)
    has_any_map := nv > 0 && (len(src.max_distance_m) == nv || len(src.backstop_distance_m) == nv || len(src.backstop_radius_m) == nv || len(src.anim_drive_stiffness) == nv || scales.anim_drive > 0)
    // Channels RGBA carry MaxDistance, BackstopDistance, BackstopRadius, and AnimDrive.
    out.weight_mode = .Vertex_Colors if has_any_map else .Auto_Top
    out.max_distance = max(scales.max_distance_m, 0)
    // Channels G and B carry per-vertex normalized backstop distance and radius;
    // component fields hold the exact per-channel maximum scales (metres), never averages.
    out.backstop_radius = max(scales.backstop_radius_m, 0)
    out.backstop_distance = max(scales.backstop_distance_m, 0)

    cfg := src.config
    if cfg.subdivision_count > 1 {
        out.substeps = u8(clamp(cfg.subdivision_count, 1, 16))
    }

    // Physical XPBD compliance matched to PBD stiffness [0..1] using the proxy
    // mesh's average vertex area, density, and substep dt:
    // stretch in m/N, dihedral bend in 1/(N m).
    avg_area_m2 := cloth_average_vertex_area(src)
    sub_dt := f32(1.0) / (CLOTH_REF_FRAME_HZ * f32(max(out.substeps, 1)))
    out.stretch_compliance = cloth_pbd_stretch_to_compliance(cfg.edge_stiffness, avg_area_m2, out.density, sub_dt, 1.0)
    out.bend_compliance = cloth_pbd_bend_to_compliance(cfg.bend_stiffness, avg_area_m2, out.density, sub_dt, 100000.0)

    // Dimensionless geodesic tether length multiplier (0 disables tethers).
    out.tether_scale = clamp(cfg.tether_scale, 0.5, 2.0) if (finite_f32(cfg.tether_stiffness) && cfg.tether_stiffness > 0 && finite_f32(cfg.tether_scale) && cfg.tether_scale > 0) else 0

    // Continuous exponential velocity damping rate (1/s) matched to 60 Hz
    // per-frame attenuation factor (1 - damping) * (1 - local_damping).
    damp_rate := cloth_frame_fraction_to_rate(cfg.damping) + cloth_frame_fraction_to_rate(cfg.local_damping)
    out.damping = clamp(damp_rate, 0.0, 60.0)

    // Dimensionless aerodynamic drag (Cd) and lift (Cl) coefficients for
    // quadratic aerodynamics F = 0.5 * rho_air * area * C * |V_rel|^2.
    if finite_f32(cfg.drag) {
        out.drag = clamp(cfg.drag, 0.0, 10.0)
    }
    if finite_f32(cfg.lift) {
        out.lift = clamp(cfg.lift, 0.0, 10.0)
    }

    // Dimensionless gravity scale relative to standard gravity (-9.80665 m/s^2).
    if cfg.use_gravity_override && finite3(cfg.gravity) {
        out.gravity_scale = clamp(-cfg.gravity.y / 9.80665, -10.0, 10.0)
    } else if finite_f32(cfg.gravity_scale) {
        out.gravity_scale = clamp(cfg.gravity_scale, -10.0, 10.0)
    }

    // Dimensionless world-motion inertia carry fraction [0..1].
    if finite_f32(cfg.inertia_scale) {
        out.inertia_scale = clamp(cfg.inertia_scale, 0.0, 1.0)
    }
    // Collision offset margin (metres).
    if finite_f32(cfg.collision_thickness_m) && cfg.collision_thickness_m > 0 {
        out.collision_margin = clamp(cfg.collision_thickness_m, 0.001, 0.5)
    }
    // Continuous exponential anim-drive rate (1/s) matched to 60 Hz per-frame
    // peak blend stiffness; channel A encodes (Low + w * (High - Low)) / peak.
    out.anim_drive = clamp(cloth_frame_fraction_to_rate(scales.anim_drive), 0.0, 300.0)
    return out
}

@(private)
point_aabb_distance :: proc "contextless" (p, lo, hi: [3]f32) -> f32 {
    c := [3]f32{
        clamp(p.x, lo.x, hi.x),
        clamp(p.y, lo.y, hi.y),
        clamp(p.z, lo.z, hi.z),
    }
    return linalg.length(p - c)
}

@(private)
segment_aabb_distance :: proc "contextless" (a, b, lo, hi, centroid: [3]f32) -> (dist_box, dist_centroid: f32) {
    ab := b - a
    ab2 := linalg.dot(ab, ab)
    q := a
    if ab2 > 1e-8 {
        t := clamp(linalg.dot(centroid - a, ab) / ab2, 0, 1)
        q = a + ab * t
    }
    dist_centroid = linalg.length(q - centroid)
    dist_box = min(point_aabb_distance(a, lo, hi), point_aabb_distance(b, lo, hi), point_aabb_distance(q, lo, hi))
    return dist_box, dist_centroid
}

// Maps bone-local colliders to the target skeleton's joint indices
// (case-insensitive). When more than CLOTH_COLLIDERS_MAX valid colliders exist,
// selects the CLOTH_COLLIDERS_MAX closest colliders by surface distance to the
// cloth proxy bounding box (tie-breaking by distance to the proxy centroid).
// When `bone_binds` is provided (bind-pose bone-to-mesh matrices), bone-local
// collider positions are transformed into mesh space before distance ranking.
cloth_colliders_from_source :: proc(
    src: ^Cloth_Source,
    bone_names: []string,
    bone_binds: []mm.Mat4 = nil,
) -> (out: mcloth.Cloth_Colliders, dropped: int) {
    if src == nil {return}
    find_bone :: proc(names: []string, want: string) -> i32 {
        if want == "" {return -1}
        for name, i in names {
            if strings.equal_fold(name, want) {return i32(i)}
        }
        return -1
    }

    Candidate :: struct {
        item:          mcloth.Cloth_Collider,
        dist_box:      f32,
        dist_centroid: f32,
        order:         int,
    }
    cands := make([dynamic]Candidate, 0, len(src.colliders), context.temp_allocator)

    has_proxy := len(src.vertices) > 0
    lo := [3]f32{max(f32), max(f32), max(f32)}
    hi := [3]f32{-max(f32), -max(f32), -max(f32)}
    centroid_sum := [3]f64{}
    if has_proxy {
        for v in src.vertices {
            if !finite3(v) {continue}
            lo = linalg.min(lo, v)
            hi = linalg.max(hi, v)
            centroid_sum += {f64(v.x), f64(v.y), f64(v.z)}
        }
    } else {
        lo, hi = {}, {}
    }
    centroid := [3]f32{
        f32(centroid_sum.x / f64(max(len(src.vertices), 1))),
        f32(centroid_sum.y / f64(max(len(src.vertices), 1))),
        f32(centroid_sum.z / f64(max(len(src.vertices), 1))),
    }

    for c, idx in src.colliders {
        pa := c.point_a
        pb := c.point_b
        ra := c.radius
        rb := c.radius_b if c.kind == .Capsule else ra
        if c.kind == .Capsule && rb < 0 {rb = ra}
        if !finite3(pa) || !finite3(pb) || !finite_f32(ra) || !finite_f32(rb) || ra < 0 || rb < 0 || !(max(ra, rb) > 0) {
            dropped += 1
            continue
        }
        // In Cloth_Collider, radius_b == 0 means uniform radius; orient a zero-radius cone tip at
        // point_a (radius = 0, radius_b > 0) so the tapered capsule keeps its exact cone geometry.
        if c.kind == .Capsule && ra > 0 && rb == 0 {
            pa, pb = pb, pa
            ra, rb = rb, ra
        }
        joint: i32 = -1
        if len(bone_names) > 0 {
            joint = find_bone(bone_names, c.bone)
            if c.bone != "" && joint < 0 {
                dropped += 1
                continue
            }
        }

        pa_mesh := pa
        pb_mesh := pb
        if bone_binds != nil && joint >= 0 && int(joint) < len(bone_binds) {
            bind := bone_binds[joint]
            pa_mesh = (bind * [4]f32{pa.x, pa.y, pa.z, 1}).xyz
            pb_mesh = (bind * [4]f32{pb.x, pb.y, pb.z, 1}).xyz
        }
        r_max := max(ra, rb)
        d_box, d_cen := segment_aabb_distance(pa_mesh, pb_mesh, lo, hi, centroid)
        d_box_surf := max(d_box - r_max, 0)
        d_cen_surf := d_cen - r_max

        item := mcloth.Cloth_Collider{
            point_a  = pa,
            radius   = ra,
            point_b  = pb,
            bone     = joint,
            kind     = c.kind,
            friction = clamp(c.friction, 0, 1),
            radius_b = rb,
        }
        append(&cands, Candidate{
            item          = item,
            dist_box      = d_box_surf,
            dist_centroid = d_cen_surf,
            order         = idx,
        })
    }

    if len(cands) > mcloth.CLOTH_COLLIDERS_MAX {
        slice.sort_by(cands[:], proc(a, b: Candidate) -> bool {
            if abs(a.dist_box - b.dist_box) > 1e-6 {return a.dist_box < b.dist_box}
            if abs(a.dist_centroid - b.dist_centroid) > 1e-6 {return a.dist_centroid < b.dist_centroid}
            return a.order < b.order
        })
        dropped += len(cands) - mcloth.CLOTH_COLLIDERS_MAX
    }

    kept := min(len(cands), mcloth.CLOTH_COLLIDERS_MAX)
    for i in 0 ..< kept {
        out.items[i] = cands[i].item
    }
    out.count = u32(kept)
    return out, dropped
}
