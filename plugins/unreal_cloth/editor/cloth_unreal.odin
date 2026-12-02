package unreal_cloth_editor

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"
import mcloth "plugins:cloth/runtime"
import cooked "project:plugins/unreal/editor/cooked"
import "project:plugins/unreal/editor/level"
import material "project:plugins/unreal/editor/material"
import umesh "project:plugins/unreal/editor/mesh"
import unreal "project:plugins/unreal/editor/package"
import unreal_scene "project:plugins/unreal/editor/scene"
import "decode"

// Cloth bridge plugin for Mirai's cloth plugin:
// - Re-exports the cooked (`ue5parse cloth`) and uncooked (`UClothingAssetCommon`)
//   proxy .mesh, Cloth, and bone-local Cloth_Colliders translators.
// - Registers Cloth_Unreal to attach Cloth + Cloth_Colliders onto imported
//   SkeletalMeshComponent entities whose SkeletalMesh binds MeshClothingAssets.

Cloth_Source :: decode.Cloth_Source
Cloth_Config_Source :: decode.Cloth_Config_Source
Cloth_Collider_Source :: decode.Cloth_Collider_Source
Cloth_Bone_Influence :: decode.Cloth_Bone_Influence
Cloth_Map_Scales :: decode.Cloth_Map_Scales
Cooked_Cloth_Asset :: decode.Cooked_Cloth_Asset

cooked_cloth_source_parse :: decode.cooked_cloth_source_parse
cooked_cloth_translate :: decode.cooked_cloth_translate
cooked_cloth_destroy :: decode.cooked_cloth_destroy
cloth_proxy_mesh_bytes :: decode.cloth_proxy_mesh_bytes
cloth_component_from_source :: decode.cloth_component_from_source
cloth_colliders_from_source :: decode.cloth_colliders_from_source
uncooked_cloth_asset_read :: decode.uncooked_cloth_asset_read
uncooked_physics_asset_colliders :: decode.uncooked_physics_asset_colliders

@(storage)
Cloth_Unreal :: struct {
    provider: unreal_scene.Translator_Provider,
}

cloth_unreal_default :: proc() -> (p: Cloth_Unreal) {
    p.provider.count = 1
    p.provider.translators[0] = {
        classes   = {0 = "SkeletalMeshComponent"},
        component = skeletal_cloth,
    }
    return
}

skeletal_cloth :: proc(c: ^unreal_scene.Context, a, k: int, e: base.Entity_Id) {
    unreal_scene.zone(c, "cloth.skeletal")
    d := c.d
    ref := d.components[k].ref
    mesh_path := level.path_of(d, ref, "SkeletalMesh")
    if mesh_path == "" {mesh_path = level.path_of(d, ref, "SkinnedAsset")}
    if mesh_path == "" {return}

    unreal_scene.library_lock(c)
    defer unreal_scene.library_unlock(c)

    obj, found := material.object_find(c.lib, mesh_path)
    if !found {return}
    p := &obj.pkg.p
    if !umesh.skeletal_mesh_is(p, obj.export) {return}

    sm_props, err := unreal.export_properties(p, obj.export, true, context.temp_allocator)
    if err.code != .None {return}
    defer unreal.properties_destroy(&sm_props)

    cloth_prop := unreal.property_find(p, &sm_props, "MeshClothingAssets")
    if cloth_prop == nil {return}
    view, verr := unreal.property_array(p, cloth_prop)
    if verr.code != .None || view.count == 0 {return}
    cloth_refs, rerr := unreal.array_object_refs(p, view, context.temp_allocator)
    if rerr.code != .None || len(cloth_refs) == 0 {return}

    fallback_phys := decode.prop_object_ref(p, &sm_props, "PhysicsAsset")

    cloth_src: decode.Cloth_Source
    has_cloth := false
    for cref in cloth_refs {
        if cref > 0 && int(cref) <= len(p.exports) {
            if src, ok := decode.uncooked_cloth_asset_read(p, int(cref) - 1, fallback_phys, c.lib, context.temp_allocator); ok {
                cloth_src = src
                has_cloth = true
                break
            }
        }
    }
    if !has_cloth {return}

    bone_names := make([dynamic]string, context.temp_allocator)
    bone_binds := make([dynamic]mm.Mat4, context.temp_allocator)
    rig_joints := make([dynamic]asset.Rig_Joint, context.temp_allocator)
    if skel, serr := umesh.skeletal_read(p, obj.export, context.temp_allocator); serr.code == .None {
        defer umesh.skeletal_mesh_destroy(&skel)
        worlds := make([]mm.Transform, len(skel.bones), context.temp_allocator)
        for b, i in skel.bones {
            append(&bone_names, strings.clone(b.name, context.temp_allocator))
            local := mm.Transform{
                position = cooked.unreal_position_to_mirai(b.translation),
                rotation = cooked.unreal_quat_to_mirai(b.rotation),
                scale    = cooked.unreal_scale_to_mirai(b.scale),
            }
            worlds[i] = local if b.parent < 0 || b.parent >= i else mm.transform_compose(worlds[b.parent], local)
            append(&bone_binds, mm.transform_matrix(worlds[i]))
            inv, inv_ok := mm.transform_inverse_matrix(worlds[i])
            append(&rig_joints, asset.Rig_Joint{node = u32(i), inverse_bind = inv if inv_ok else mm.Mat4(1)})
        }
    }

    proxy_name := fmt.tprintf("%s_cloth_proxy", cloth_src.name)
    proxy_id, proxy_path, import_info := unreal_scene.asset_place(c, asset.KIND_MESH, proxy_name, 0, ".mesh")
    skeleton_id: base.Asset_Id
    if mi, has_mi := c.meshes[mesh_path]; has_mi {skeleton_id = mi.skeleton}
    mesh_bytes, _, merr := decode.cloth_proxy_mesh_bytes(&cloth_src, proxy_id, &import_info, context.temp_allocator, skeleton_id = skeleton_id, joints = rig_joints[:])
    if merr != .None {
        unreal_scene.warn(c, "%s: cloth proxy mesh could not be built (%v)", cloth_src.name, merr)
        return
    }
    if !unreal_scene.asset_write(c, proxy_id, proxy_name, proxy_path, mesh_bytes, "cloth proxy") {return}

    comp := decode.cloth_component_from_source(&cloth_src, proxy_id)
    if !unreal_scene.component_set(c, e, "Cloth", &comp) {return}

    cols, dropped := decode.cloth_colliders_from_source(&cloth_src, bone_names[:], bone_binds[:])
    if dropped > 0 {
        unreal_scene.warn(c, "%s: %d cloth colliders omitted (unknown bone or past %d limit)", cloth_src.name, dropped, mcloth.CLOTH_COLLIDERS_MAX)
    }
    if cols.count > 0 {
        unreal_scene.component_set(c, e, "Cloth_Colliders", &cols)
    }
}
