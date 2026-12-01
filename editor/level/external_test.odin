package level

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"
import fixture "project:plugins/unreal/editor/fixture/files"
import unreal "project:plugins/unreal/editor/package"

@(test)
an_external_actor_package_is_named_by_the_hash_of_its_actor_path :: proc(t:^testing.T) {
    // A package that Unreal 5 created for the actor, D/TV/W2Z118IO3S07FEGMDHZK2E.
    digits:=actor_package_digits("/Game/ScifiJungle/Maps/ExampleLevel_Jungle01.ExampleLevel_Jungle01:PersistentLevel.WorldDataLayers")
    testing.expect_value(t,digits,"DTVW2Z118IO3S07FEGMDHZK2E")
    testing.expect(t,external_name_matches("/Game/__ExternalActors__/ScifiJungle/Maps/ExampleLevel_Jungle01/D/TV/W2Z118IO3S07FEGMDHZK2E","/Game/ScifiJungle/Maps/ExampleLevel_Jungle01.ExampleLevel_Jungle01:PersistentLevel.WorldDataLayers"),"the reduced layout, 1/2/22")
    testing.expect(t,external_name_matches("/Game/__ExternalActors__/Map/DT/VW/2Z118IO3S07FEGMDHZK2E","/Game/ScifiJungle/Maps/ExampleLevel_Jungle01.ExampleLevel_Jungle01:PersistentLevel.WorldDataLayers"),"the original layout, 2/2/21")
    testing.expect(t,!external_name_matches("/Game/__ExternalActors__/Map/D/TV/W2Z118IO3S07FEGMDHZK2F","/Game/ScifiJungle/Maps/ExampleLevel_Jungle01.ExampleLevel_Jungle01:PersistentLevel.WorldDataLayers"))
}

@(private="file")
external_actor :: proc(content,relative,actor,label:string) {
    w:=fixture.writer_make({package_name=fmt.tprintf("/Game/__ExternalActors__/Maps/World/%s",relative)})
    map_package:=fixture.import_add(&w,{"/Script/CoreUObject","Package","/Game/Maps/World",0})
    world:=fixture.import_add(&w,{"/Script/Engine","World","Map",map_package})
    level:=fixture.import_add(&w,{"/Script/Engine","Level","PersistentLevel",world})
    props:=fixture.bytes_make()
    fixture.str_property(&props,&w,"ActorLabel",label)
    fixture.none(&props,&w);fixture.put_u32(&props,0)
    fixture.export_add(&w,{class=fixture.engine_class(&w,"Actor"),outer=level,name=actor,data=props.data[:]})
    path:=fmt.tprintf("%s/__ExternalActors__/Maps/World/%s.uasset",content,relative)
    os.make_directory_all(path[:len(path)-len("/xxxxxxxxxxxxxxxxxxxxxx.uasset")])
    _=os.write_entire_file(path,fixture.package_bytes(&w))
}

// Two packages with the actor Sky_0, one named by the hash of its path, and
// two with Ground_0, neither of them: one of each is read, as Unreal loads
// it, and the other is told.
@(test)
of_two_external_packages_with_the_same_actor_one_is_read :: proc(t:^testing.T) {
    directory,_:=os.temp_directory(context.temp_allocator)
    top:=fmt.tprintf("%s/mirai-unreal-external-%d",directory,os.get_pid())
    os.remove_all(top)
    defer os.remove_all(top)
    content:=fmt.tprintf("%s/Content",top)
    os.make_directory_all(fmt.tprintf("%s/Maps",content))
    l:=fixture.level_begin("/Game/Maps/World")
    l.properties=fixture.bytes_make()
    fixture.bool_property(&l.properties,&l.w,"bUseExternalActors",true)
    _=os.write_entire_file(fmt.tprintf("%s/Maps/World.umap",content),fixture.level_bytes(&l))

    sky:=actor_package_digits("/Game/Maps/World.Map:PersistentLevel.Sky_0")
    external_actor(content,"0/00/0000000000000000000000","Sky_0","Sky left behind")
    external_actor(content,fmt.tprintf("%s/%s/%s",sky[:1],sky[1:3],sky[3:]),"Sky_0","Sky")
    external_actor(content,"1/AA/AAAAAAAAAAAAAAAAAAAAAA","Ground_0","Ground")
    external_actor(content,"2/BB/BBBBBBBBBBBBBBBBBBBBBB","Ground_0","Ground left behind")
    external_actor(content,"3/CC/CCCCCCCCCCCCCCCCCCCCCC","Rock_0","Rock")

    lib:Library
    library_init(&lib,[]unreal.Source_Mount{{"/Game",content}})
    defer library_destroy(&lib)
    map_index,find_error:=library_find(&lib,"/Game/Maps/World")
    if !testing.expect_value(t,find_error.code,unreal.Error_Code.None) {return}
    d:Document
    if !testing.expect_value(t,document_open(&d,&lib,map_index).code,unreal.Error_Code.None) {return}
    defer document_destroy(&d)
    labels:[dynamic]string
    labels.allocator=context.temp_allocator
    for actor in d.actors {append(&labels,actor.label)}
    testing.expect_value(t,len(labels),3)
    for label in labels {testing.expectf(t,label=="Sky" || label=="Ground" || label=="Rock","%s is read",label)}
    if !testing.expect_value(t,len(d.superseded),2) {return}
    for item in d.superseded {
        switch item.actor {
        case "/Game/Maps/World.Map:PersistentLevel.Sky_0":
            testing.expect_value(t,item.left,"/Game/__ExternalActors__/Maps/World/0/00/0000000000000000000000")
        case "/Game/Maps/World.Map:PersistentLevel.Ground_0":
            testing.expect_value(t,item.left,"/Game/__ExternalActors__/Maps/World/2/BB/BBBBBBBBBBBBBBBBBBBBBB")
        case:
            testing.expectf(t,false,"%s was not left",item.actor)
        }
    }
}

// In World Partition, an external actor attached to a component of another
// actor references that parent via a cross-package import (object < 0) whose
// outer chain walks through PersistentLevel; it must resolve to the parent
// component and inherit its world transform, including across chains and to
// actors stored in the map package itself.
@(test)
an_external_actor_attached_to_another_inherits_its_world_transform :: proc(t:^testing.T) {
    directory,_:=os.temp_directory(context.temp_allocator)
    top:=fmt.tprintf("%s/mirai-unreal-external-attach-%d",directory,os.get_pid())
    os.remove_all(top)
    defer os.remove_all(top)
    content:=fmt.tprintf("%s/Content",top)
    os.make_directory_all(fmt.tprintf("%s/Maps",content))

    l:=fixture.level_begin("/Game/Maps/World")
    l.properties=fixture.bytes_make()
    fixture.bool_property(&l.properties,&l.w,"bUseExternalActors",true)
    map_base:=fixture.actor_add(&l,fixture.engine_class(&l.w,"StaticMeshActor"),"MapBase_0","MapBase")
    map_base_props:=fixture.bytes_make()
    fixture.vector_property(&map_base_props,&l.w,"RelativeLocation",{500,0,0})
    fixture.actor_set(&l,map_base,fixture.component_add(&l,map_base,fixture.engine_class(&l.w,"StaticMeshComponent"),"StaticMeshComponent0",map_base_props))
    _=os.write_entire_file(fmt.tprintf("%s/Maps/World.umap",content),fixture.level_bytes(&l))

    write_external :: proc(
        content,relative,actor_name,label,comp_name:string,
        loc:[3]f64,rot:[3]f32,
        parent_actor,parent_comp:string,
    ) {
        w:=fixture.writer_make({package_name=fmt.tprintf("/Game/__ExternalActors__/Maps/World/%s",relative)})
        map_pkg:=fixture.import_add(&w,{"/Script/CoreUObject","Package","/Game/Maps/World",0})
        world:=fixture.import_add(&w,{"/Script/Engine","World","Map",map_pkg})
        lvl:=fixture.import_add(&w,{"/Script/Engine","Level","PersistentLevel",world})
        parent_ref:i32
        if parent_actor!="" {
            pa:=fixture.import_add(&w,{"/Script/Engine","StaticMeshActor",parent_actor,lvl})
            parent_ref=fixture.import_add(&w,{"/Script/Engine","StaticMeshComponent",parent_comp,pa})
        }
        // Actor export is 1, root component export is 2.
        aprops:=fixture.bytes_make()
        fixture.object_property(&aprops,&w,"RootComponent",2)
        fixture.str_property(&aprops,&w,"ActorLabel",label)
        fixture.none(&aprops,&w);fixture.put_u32(&aprops,0)
        actor_ref:=fixture.export_add(&w,{class=fixture.engine_class(&w,"StaticMeshActor"),outer=lvl,name=actor_name,data=aprops.data[:]})
        cprops:=fixture.bytes_make()
        if parent_ref!=0 {fixture.object_property(&cprops,&w,"AttachParent",parent_ref)}
        if loc!={} {fixture.vector_property(&cprops,&w,"RelativeLocation",loc)}
        if rot!={} {fixture.rotator_property(&cprops,&w,"RelativeRotation",rot)}
        fixture.none(&cprops,&w);fixture.put_u32(&cprops,0)
        fixture.export_add(&w,{class=fixture.engine_class(&w,"StaticMeshComponent"),outer=actor_ref,name=comp_name,data=cprops.data[:]})
        path:=fmt.tprintf("%s/__ExternalActors__/Maps/World/%s.uasset",content,relative)
        os.make_directory_all(path[:len(path)-len("/xxxxxxxxxxxxxxxxxxxxxx.uasset")])
        _=os.write_entire_file(path,fixture.package_bytes(&w))
    }

    write_external(content,"1/AA/AAAAAAAAAAAAAAAAAAAAAA","Train_Base","TrainBase","StaticMeshComponent0",{1000,2000,300},{0,90,0},"","")
    write_external(content,"2/BB/BBBBBBBBBBBBBBBBBBBBBB","Train_Power","TrainPower","StaticMeshComponent0",{100,0,50},{},"Train_Base","StaticMeshComponent0")
    write_external(content,"3/CC/CCCCCCCCCCCCCCCCCCCCCC","Spark_0","Spark","StaticMeshComponent0",{0,200,0},{},"Train_Power","StaticMeshComponent0")
    write_external(content,"4/DD/DDDDDDDDDDDDDDDDDDDDDD","Lantern_0","Lantern","StaticMeshComponent0",{0,0,200},{},"MapBase_0","StaticMeshComponent0")

    lib:Library
    library_init(&lib,[]unreal.Source_Mount{{"/Game",content}})
    defer library_destroy(&lib)
    map_index,find_error:=library_find(&lib,"/Game/Maps/World")
    if !testing.expect_value(t,find_error.code,unreal.Error_Code.None) {return}
    d:Document
    if !testing.expect_value(t,document_open(&d,&lib,map_index).code,unreal.Error_Code.None) {return}
    defer document_destroy(&d)

    find_actor :: proc(d:^Document,label:string) -> int {
        for a,i in d.actors {if a.label==label {return i}}
        return -1
    }
    base_idx:=find_actor(&d,"TrainBase")
    power_idx:=find_actor(&d,"TrainPower")
    spark_idx:=find_actor(&d,"Spark")
    lantern_idx:=find_actor(&d,"Lantern")
    map_base_idx:=find_actor(&d,"MapBase")
    if !testing.expect(t,base_idx>=0 && power_idx>=0 && spark_idx>=0 && lantern_idx>=0 && map_base_idx>=0) {return}

    testing.expect_value(t,d.components[d.actors[power_idx].root].parent,d.actors[base_idx].root)
    testing.expect_value(t,d.components[d.actors[spark_idx].root].parent,d.actors[power_idx].root)
    testing.expect_value(t,d.components[d.actors[lantern_idx].root].parent,d.actors[map_base_idx].root)

    // TrainBase: UE (1000, 2000, 300) cm -> Mirai (20, 3, -10) m, yaw +90 (+X_ue -> +Y_ue = +X_mirai, +Y_ue -> -X_ue = +Z_mirai).
    // TrainPower local (100, 0, 50) cm -> Mirai offset (+1, +0.5, 0) -> (21, 3.5, -10).
    // Spark local (0, 200, 0) cm -> Mirai offset (0, 0, +2) -> (21, 3.5, -8).
    // MapBase: UE (500, 0, 0) -> Mirai (0, 0, -5); Lantern local (0, 0, 200) -> (0, 2, -5).
    power_w,power_ok,power_err:=actor_world(&d,power_idx)
    testing.expect(t,power_ok && power_err.code==.None)
    testing.expectf(t,linalg.length(power_w.position-[3]f32{21,3.5,-10})<1e-4,"TrainPower world=%v, expected (21, 3.5, -10)",power_w.position)

    spark_w,spark_ok,spark_err:=actor_world(&d,spark_idx)
    testing.expect(t,spark_ok && spark_err.code==.None)
    testing.expectf(t,linalg.length(spark_w.position-[3]f32{21,3.5,-8})<1e-4,"Spark world=%v, expected (21, 3.5, -8)",spark_w.position)

    lantern_w,lantern_ok,lantern_err:=actor_world(&d,lantern_idx)
    testing.expect(t,lantern_ok && lantern_err.code==.None)
    testing.expectf(t,linalg.length(lantern_w.position-[3]f32{0,2,-5})<1e-4,"Lantern world=%v, expected (0, 2, -5)",lantern_w.position)
}
