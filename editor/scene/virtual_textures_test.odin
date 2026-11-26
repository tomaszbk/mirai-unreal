package unreal_scene

import "core:testing"
import fixture "project:plugins/unreal/editor/fixture"
import "project:plugins/unreal/editor/level"
import unreal "project:plugins/unreal/editor/package"

// A landscape that writes a runtime virtual texture is its writer, with its
// material.
@(test)
a_landscape_writes_its_runtime_virtual_textures_with_its_material :: proc(t:^testing.T) {
    p:=fixture.landscape_map(virtual_textures={"/Game/RVT/RVT_Ground"})
    lib:level.Library
    level.library_init(&lib,nil)
    defer level.library_destroy(&lib)
    map_index,_:=level.library_add(&lib,"/Game/Map",&p)
    d:level.Document
    if !testing.expect_value(t,level.document_open(&d,&lib,map_index).code,unreal.Error_Code.None) {return}
    defer level.document_destroy(&d)
    c:=Context{d=&d}
    writers:=virtual_texture_writers(&c)
    if !testing.expect_value(t,len(writers),1) {return}
    testing.expect_value(t,writers[0].texture,"/Game/RVT/RVT_Ground.RVT_Ground")
    testing.expect_value(t,writers[0].material,"/Game/M_Ground.M_Ground")
}
