package unreal_editor

import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/import/sources"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:editor"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"
import fixture "project:plugins/unreal/editor/fixture/files"
import fx "project:plugins/unreal/editor/material/fixture"
import uasset "project:plugins/unreal/editor/model"
import unreal_scene "project:plugins/unreal/editor/scene"

// The world of a game with this plugin, whose types the prefab of an import
// is written in, and the formats the editor finds in it.
@(private)
@(test_world,editor="Import_Editor")
Import_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    disabled:core.Table(core.Disabled),
    transforms:core.Table(core.Transform),
    meshes:core.Table(render.Mesh_Renderer),
    hidden:core.Table(render.Hidden),
}

@(private)
Import_Editor :: struct {format:Unreal_Format,maps:Unreal_Maps}

// This plugin as the project at root has it, enabled: a folder for each part
// it declares, with the shaders its programs include. Its folder.
@(private="file")
plugin_add :: proc(t:^testing.T,root:string) -> (plugin:string,ok:bool) {
    plugin=fmt.tprintf("%s/plugins/unreal",root)
    for part in ([]string{"editor","shaders"}) {os.make_directory_all(fmt.tprintf("%s/%s",plugin,part))}
    for name in ([]string{"plugin.mirai","shaders/unreal_noise.slang"}) {
        data,read_error:=os.read_entire_file(fmt.tprintf("%s/../%s",#directory,name),context.temp_allocator)
        if !testing.expectf(t,read_error==nil,"the plugin's %s reads",name) {return}
        _=os.write_entire_file(fmt.tprintf("%s/%s",plugin,name),data)
    }
    manifest_path:=project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator)
    m,_:=project.manifest_read(manifest_path)
    base.text_set(m.plugins[0][:],"unreal")
    return plugin,testing.expect_value(t,project.manifest_write(manifest_path,&m).code,project.Error_Code.None)
}

@(private="file")
temp_folder :: proc(name:string) -> string {
    directory,_:=os.temp_directory(context.temp_allocator)
    path,_:=strings.replace_all(fmt.tprintf("%s/mirai-unreal-%d-%s",strings.trim_right(directory,"/\\"),os.get_pid(),name),"\\","/",context.temp_allocator)
    os.remove_all(path)
    os.make_directory_all(path)
    return path
}

// A project in a temp folder, and its assets folder, where sources go.
@(private="file")
project_folder :: proc(name:string) -> (root,assets:string) {
    root=temp_folder(name)
    m:=project.manifest_default("Imports")
    project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
    assets=fmt.tprintf("%s/assets",root)
    os.make_directory_all(assets)
    return
}

// The store whose caches imports keep what they build, in folder.
@(private="file")
store_open :: proc(t:^testing.T,folder:string) -> (s:store.Store,ok:bool) {
    error:store.Error
    s,error=store.open(fmt.tprintf("%s/store",folder))
    return s,testing.expect_value(t,error,store.Error.None)
}

// A quad of a StaticMesh saved by UE4 as RawMesh, in two slots.
@(private="file")
unreal_quad :: proc() -> []u8 {
    up:=[3]f32{0,0,1}
    f:fixture.Mesh_Fixture
    f.layout=.Raw_Mesh
    f.positions=slice.clone([][3]f32{{0,0,0},{100,0,0},{100,100,0},{0,100,0}},context.temp_allocator)
    f.corners=slice.clone([]u32{0,2,1, 0,3,2},context.temp_allocator)
    f.normals=slice.clone([][3]f32{up,up,up,up,up,up},context.temp_allocator)
    f.uvs=slice.clone([][2]f32{{0,1},{1,0},{1,1},{0,1},{0,0},{1,0}},context.temp_allocator)
    f.groups=slice.clone([]u32{0,1},context.temp_allocator)
    f.smoothing=slice.clone([]u32{1,1},context.temp_allocator)
    f.slots=slice.clone([]fixture.Mesh_Slot{{name="Wood",imported_name="Wood",material="/Game/Materials/M_Wood"},{name="Metal",imported_name="Metal",material="/Game/Materials/M_Metal"}},context.temp_allocator)
    return fixture.static_mesh_package(f)
}

// The formats the editor imports with this plugin: those of the engine and the one it gives.
@(private="file")
formats_with_unreal :: proc() -> []importer.Format {
    out:=make([dynamic]importer.Format,context.temp_allocator)
    append(&out,..sources.FORMATS[:])
    append(&out,unreal_format_default().provider.format)
    return out[:]
}

// The assets of a package of root in its assets, the caches of what it
// builds in s, as the editor writes them before the prefab of their nodes
// (cook/prefab, which needs the types of a game).
@(private="file")
package_import :: proc(path,root:string,formats:[]importer.Format,s:^store.Store) -> (report:importer.Import_Report,error:importer.Error) {
    options:=importer.Import_Options{root=root,store=s,documents=fmt.tprintf("%s/assets",root)}
    model:importer.Imported_Model
    if model,error=importer.import_model(path,formats,options);error.code!=.None {return}
    defer importer.model_destroy(&model)
    return importer.import_write(&model,options)
}

@(test)
an_unreal_static_mesh_imports_as_its_mesh_and_materials :: proc(t:^testing.T) {
    root,assets:=project_folder("static")
    defer os.remove_all(root)
    path:=fmt.tprintf("%s/SM_Fixture.uasset",assets)
    _=os.write_entire_file(path,unreal_quad())
    formats:=formats_with_unreal()
    testing.expect_value(t,sources.source_kind(path,formats),sources.Source_Kind.Model)
    testing.expect_value(t,sources.source_kind(path,sources.FORMATS[:]),sources.Source_Kind.None)
    testing.expect_value(t,uasset.model_folder(path),"Fixture")
    s,opened:=store_open(t,root)
    if !opened {return}
    defer store.close(&s)
    report,error:=package_import(path,root,formats,&s)
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    defer importer.report_destroy(&report)
    kinds:map[asset.Fourcc]int
    kinds.allocator=context.temp_allocator
    for written in report.assets {kinds[written.kind]+=1}
    testing.expect_value(t,kinds[asset.KIND_MESH],1)
    testing.expect_value(t,kinds[asset.KIND_MATERIAL],2)
}

@(test)
an_unreal_skeletal_mesh_imports_as_its_skinned_mesh_skeleton_and_materials :: proc(t:^testing.T) {
    root,assets:=project_folder("skeletal")
    defer os.remove_all(root)
    path:=fmt.tprintf("%s/SK_Fixture.uasset",assets)
    _=os.write_entire_file(path,fixture.skeletal_mesh_package(fixture.skeletal_figure(.UE5)))
    s,opened:=store_open(t,root)
    if !opened {return}
    defer store.close(&s)
    report,error:=package_import(path,root,formats_with_unreal(),&s)
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    defer importer.report_destroy(&report)
    kinds:map[asset.Fourcc]int
    kinds.allocator=context.temp_allocator
    for written in report.assets {
        kinds[written.kind]+=1
        if written.kind==asset.KIND_MESH || written.kind==asset.KIND_SKELETON {
            a:asset.Asset
            testing.expectf(t,asset.asset_load(&a,written.path,context.temp_allocator)==.None,"%s reads back",written.name)
            asset.asset_close(&a)
        }
    }
    testing.expect_value(t,kinds[asset.KIND_MESH],1)
    testing.expect_value(t,kinds[asset.KIND_SKELETON],1)
    testing.expect_value(t,kinds[asset.KIND_MATERIAL],2)
    testing.expect_value(t,len(report.skeleton_ids),1)
}

// A package cut at any length, or with any byte changed, is either imported
// or refused: never a crash and never a leak (the runner checks the memory).
@(test)
damaged_unreal_packages_are_imported_or_refused :: proc(t:^testing.T) {
    folder:=temp_folder("fuzz")
    defer os.remove_all(folder)
    // An empty /Engine of its own: the same attempts with or without Unreal installed.
    options:=uasset.Options{engine_content=fmt.tprintf("%s/Engine",folder)}
    _=os.make_directory(options.engine_content)
    formats:=[1]importer.Format{uasset.format(&options)}
    path:=fmt.tprintf("%s/subject.uasset",folder)
    attempt :: proc(path:string,data:[]u8,formats:[]importer.Format,imported,refused:^int) {
        if os.write_entire_file(path,data)!=nil {return}
        model,error:=importer.import_model(path,formats)
        if error.code==.None {
            importer.model_destroy(&model)
            imported^+=1
        } else {refused^+=1}
    }
    for bytes in ([?][]u8{unreal_quad(),fixture.skeletal_mesh_package(fixture.skeletal_figure(.UE5))}) {
        imported,refused:=0,0
        for length in 0..<len(bytes) {attempt(path,bytes[:length],formats[:],&imported,&refused)}
        mutated:=make([]u8,len(bytes),context.temp_allocator)
        for position:=0;position<len(bytes);position+=1+len(bytes)/1000 {
            copy(mutated,bytes)
            mutated[position]~=0xff
            attempt(path,mutated,formats[:],&imported,&refused)
            copy(mutated,bytes)
            mutated[position]=0
            attempt(path,mutated,formats[:],&imported,&refused)
        }
        testing.expectf(t,refused>0,"some of the %d damaged packages are refused",imported+refused)
    }
}

// A map with one StaticMeshActor showing the quad, and the Unreal project
// that holds both, next to a project of Mirai.
// A project, and an Unreal project with a map of a mesh: in the assets of
// the project when inside, beside it otherwise.
@(private="file")
unreal_level_folders :: proc(name:string,inside:=true) -> (top,mirai,level:string) {
    top=temp_folder(name)
    mirai=fmt.tprintf("%s/project",top)
    os.make_directory_all(mirai)
    m:=project.manifest_default("Levels")
    project.manifest_write(project.path(mirai,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
    unreal:=fmt.tprintf("%s/assets/Unreal",mirai) if inside else fmt.tprintf("%s/Unreal",top)
    os.make_directory_all(fmt.tprintf("%s/Content/Meshes",unreal))
    os.make_directory_all(fmt.tprintf("%s/Content/Maps",unreal))
    _=os.write_entire_file(fmt.tprintf("%s/Levels.uproject",unreal),"{}")
    _=os.write_entire_file(fmt.tprintf("%s/Content/Meshes/SM_Fixture.uasset",unreal),unreal_quad())
    l:=fixture.level_begin("/Game/Maps/Room")
    mesh:=fixture.package_object(&l.w,"/Game/Meshes/SM_Fixture","/Script/Engine","StaticMesh","SM_Fixture")
    actor:=fixture.actor_add(&l,fixture.engine_class(&l.w,"StaticMeshActor"),"StaticMeshActor_0","Table")
    props:=fixture.bytes_make()
    fixture.object_property(&props,&l.w,"StaticMesh",mesh)
    root:=fixture.component_add(&l,actor,fixture.engine_class(&l.w,"StaticMeshComponent"),"StaticMeshComponent0",props)
    fixture.actor_set(&l,actor,root)
    level=fmt.tprintf("%s/Content/Maps/Room.umap",unreal)
    _=os.write_entire_file(level,fixture.level_bytes(&l))
    return
}

// The importer of maps claims a map and nothing else, and imports it where
// it is: a scene in the assets of its project with the assets it names, and
// its Surface program with Unreal's noise, which it includes, in the shaders
// of the project. Importing it again writes the same scene with the same ids.
// Without this plugin, the project has every asset and program they name.
@(test)
an_unreal_map_imports_as_a_scene_of_its_project :: proc(t:^testing.T) {
    top,mirai,level:=unreal_level_folders("level",inside=false)
    defer os.remove_all(top)
    moving_quad(top)
    plugin,added:=plugin_add(t,mirai)
    if !added {return}
    s,opened:=store_open(t,top)
    if !opened {return}
    defer store.close(&s)
    maps:=unreal_maps_default().provider.source
    head,_:=os.read_entire_file(level,context.temp_allocator)
    testing.expect(t,maps.claims(level,head[:min(len(head),importer.SNIFF_BYTES)]),"a map is claimed")
    quad:=unreal_quad()
    testing.expect(t,!maps.claims(fmt.tprintf("%s/Unreal/Content/Meshes/SM_Fixture.uasset",top),quad[:min(len(quad),importer.SNIFF_BYTES)]),"a package is a model, not a map")
    documents:=fmt.tprintf("%s/assets/levels",mirai)
    scene:=fmt.tprintf("%s/Room/Room.scene",documents)
    scene_id:base.Asset_Id
    for pass in 0..<2 {
        state:=new(Map_State)
        report,error:=maps.run(state,level,"",{root=mirai,store=&s,documents=documents},context.allocator)
        maps.release(state,context.allocator)
        if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
        defer importer.report_destroy(&report)
        slashed,_:=strings.replace_all(scene,"\\","/",context.temp_allocator)
        found:base.Asset_Id
        for entry in report.assets {if entry.kind==asset.KIND_SCENE && entry.path==slashed {found=entry.id}}
        testing.expect_value(t,report.root,found)
        testing.expect(t,found!={},"the report lists the scene")
        testing.expect(t,len(report.assets)>1,"and the assets it names")
        if pass==0 {scene_id=found} else {testing.expect_value(t,found,scene_id)}
        if pass==0 {
            if testing.expect_value(t,len(report.programs),1) {
                text,_:=os.read_entire_file(fmt.tprintf("%s/shaders/%s.slang",mirai,report.programs[0]),context.temp_allocator)
                testing.expect(t,strings.contains(string(text),"#include \"unreal_noise.slang\""),"the program is a file of the project that includes Unreal's noise")
            }
        } else {
            testing.expect_value(t,len(report.programs),0)
        }
    }
    testing.expect(t,os.exists(fmt.tprintf("%s/shaders/unreal_noise.slang",mirai)),"Unreal's noise is a file of the project")
    testing.expect(t,!os.exists(fmt.tprintf("%s/assets/Maps",mirai)) && !os.exists(fmt.tprintf("%s/assets/levels/Maps",mirai)),"the map is not copied into the project")
    os.remove_all(plugin)
    r:asset.Registry
    if !testing.expect(t,asset.registry_init(&r,fmt.tprintf("%s/assets",mirai),"",context.allocator)) {return}
    defer asset.registry_destroy(&r)
    testing.expect_value(t,asset.registry_scan(&r),asset.Error.None)
    missing:=make([dynamic]asset.Registry_Missing,context.temp_allocator)
    asset.registry_missing(&r,&missing)
    testing.expectf(t,len(missing)==0,"every id an asset names is a file of the project: %v",missing[:])
}

// A real map: MIRAI_UNREAL_MAP into the project at MIRAI_UNREAL_PROJECT, with
// what it reports on the log, the caches of what it builds in the store at
// MIRAI_UNREAL_STORE (a temp folder without it). Without the first two it
// does not run.
@(test)
an_unreal_map_of_the_environment_imports :: proc(t:^testing.T) {
    level,has_level:=os.lookup_env("MIRAI_UNREAL_MAP",context.temp_allocator)
    project_root,has_project:=os.lookup_env("MIRAI_UNREAL_PROJECT",context.temp_allocator)
    if !has_level || !has_project {return}
    folder,_:=os.lookup_env("MIRAI_UNREAL_STORE",context.temp_allocator)
    if folder=="" {folder=temp_folder("environment-store")}
    s,opened:=store.open(folder)
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&s)
    report,error:=unreal_scene.level_import(level,{root=project_root,store=&s,documents=fmt.tprintf("%s/assets",project_root)})
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    defer unreal_scene.level_report_destroy(&report)
    fmt.printfln("scene %s: %d entities, %d meshes, %.1f s",report.scene_path,report.entities,report.meshes,report.seconds)
    for c in report.classes {fmt.printfln("  %d/%d %s",c.translated,c.actors,c.class)}
    for warning in report.imports.warnings {fmt.printfln("warning: %s",warning)}
}

// A quad of an Unreal StaticMesh whose material moves its texture and is
// rough by Unreal's noise: a Surface program that includes it.
@(private="file")
moving_quad :: proc(top:string) -> string {
    unreal:=fmt.tprintf("%s/Unreal",top)
    for folder in ([?]string{"Meshes","M","T"}) {os.make_directory_all(fmt.tprintf("%s/Content/%s",unreal,folder))}
    _=os.write_entire_file(fmt.tprintf("%s/Levels.uproject",unreal),"{}")
    pixels:=make([]u8,4*4*4,context.temp_allocator)
    for &v,i in pixels {v=u8(i*13)}
    _=os.write_entire_file(fmt.tprintf("%s/Content/T/T_Albedo.uasset",unreal),fx.texture_package("/Game/T/T_Albedo","T_Albedo",pixels,4,4))
    p:=fx.package_make()
    flow:=fx.export(&p,fx.class(&p,"/Script/Engine","Material"),0,"M_Flow",nil)
    pan:=fx.writer(&p)
    fx.float_put(&pan,"SpeedX",0.1)
    panner:=fx.export(&p,fx.class(&p,"/Script/Engine","MaterialExpressionPanner"),flow,"Pan",fx.finish(&pan))
    noise:=fx.writer(&p)
    fx.int_put(&noise,"Levels",2)
    noisy:=fx.export(&p,fx.class(&p,"/Script/Engine","MaterialExpressionNoise"),flow,"Noise",fx.finish(&noise))
    sample:=fx.writer(&p)
    fx.object_put(&sample,"Texture",fx.external(&p,"/Game/T/T_Albedo","/Script/Engine","Texture2D","T_Albedo"))
    fx.input_put(&sample,"Coordinates","ExpressionInput",{expression=panner})
    moving:=fx.export(&p,fx.class(&p,"/Script/Engine","MaterialExpressionTextureSample"),flow,"Albedo",fx.finish(&sample))
    m:=fx.writer(&p)
    fx.input_put(&m,"BaseColor","ColorMaterialInput",{expression=moving,mask={true,true,true,false}})
    fx.input_put(&m,"Roughness","ScalarMaterialInput",{expression=noisy})
    p.exports[flow-1].data=fx.finish(&m)
    _=os.write_entire_file(fmt.tprintf("%s/Content/M/M_Flow.uasset",unreal),fx.package_bytes(&p,"/Game/M/M_Flow"))
    up:=[3]f32{0,0,1}
    f:fixture.Mesh_Fixture
    f.layout=.Raw_Mesh
    f.positions=slice.clone([][3]f32{{0,0,0},{100,0,0},{100,100,0},{0,100,0}},context.temp_allocator)
    f.corners=slice.clone([]u32{0,2,1, 0,3,2},context.temp_allocator)
    f.normals=slice.clone([][3]f32{up,up,up,up,up,up},context.temp_allocator)
    f.uvs=slice.clone([][2]f32{{0,1},{1,0},{1,1},{0,1},{0,0},{1,0}},context.temp_allocator)
    f.groups=slice.clone([]u32{0,0},context.temp_allocator)
    f.smoothing=slice.clone([]u32{1,1},context.temp_allocator)
    f.slots=slice.clone([]fixture.Mesh_Slot{{name="Flow",imported_name="Flow",material="/Game/M/M_Flow"}},context.temp_allocator)
    path:=fmt.tprintf("%s/Content/Meshes/SM_Fixture.uasset",unreal)
    _=os.write_entire_file(path,fixture.static_mesh_package(f))
    return path
}

// Takes the import that runs when it ends, as the frames of the editor do.
@(private="file")
import_wait :: proc(s:^editor.Session) {
    for s.importer.running!=nil || s.build!=nil && s.build.programs.job!=nil {
        editor.import_poll(s)
        if s.build!=nil {editor.programs_poll(s)}
        time.sleep(time.Millisecond)
    }
}

// An import of this format that writes a Surface program asks the editor for
// the programs of the project to be published, so that its materials show
// without waiting for another change; one that writes none does not.
@(test)
an_import_that_writes_programs_publishes_the_programs_of_the_project :: proc(t:^testing.T) {
    top:=temp_folder("editor-import")
    defer os.remove_all(top)
    root:=fmt.tprintf("%s/project",top)
    assets_root:=project.path(root,"assets",allocator=context.temp_allocator)
    os.make_directory_all(assets_root)
    m:=project.manifest_default("Imports")
    project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
    if _,added:=plugin_add(t,root);!added {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=assets_root,capacity=64})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets}
    // The library in use gives the format of this plugin, as the editor finds
    // it, and the components the prefab of an import is written in.
    info,described:=test_info(t,Import_World)
    if !described {return}
    defer test_info_destroy(&info)
    build:editor.Build_State
    importer:editor.Importer
    content:=new(editor.Content)
    defer free(content)
    kept,opened:=store_open(t,top)
    if !opened {return}
    defer store.close(&kept)
    s:=editor.Session{app=&app,build=&build,importer=&importer,content=content,info=&info,has_project=true,project_root=root,engine_root=top,store=kept}
    source:=moving_quad(assets_root)
    // The failure to publish is logged as an error; it is what is expected here.
    context.logger=log.nil_logger()
    defer editor.import_end(&s)
    if !testing.expectf(t,editor.import_file(&s,source),"%s",string(importer.message[:importer.message_length])) {return}
    // While it runs nothing else writes assets: another import and saving are refused, saying why.
    testing.expect(t,!editor.import_file(&s,source) && strings.contains(string(importer.message[:importer.message_length]),"is being imported"))
    import_wait(&s)
    testing.expect(t,importer.status.ok && !importer.status.importing && len(importer.written)>0,"the status says it ended and what it wrote")
    testing.expect(t,os.exists(fmt.tprintf("%s/shaders/unreal_noise.slang",root)),"the program is written into the shaders of the project with Unreal's noise")
    testing.expect(t,os.exists(fmt.tprintf("%s/Unreal/Content/Meshes/Fixture",assets_root)),"into the folder its format says, beside its source")
    testing.expect_value(t,build.programs.serial,u64(1))
    delete(build.programs.message)
    // A map from outside, whose bytes the format of packages reads too, is a
    // map: it is imported where it is and nothing of it is copied.
    map_top,_,level:=unreal_level_folders("editor-map",inside=false)
    defer os.remove_all(map_top)
    if !testing.expectf(t,editor.import_file(&s,level,folder="hotel"),"%s",string(importer.message[:importer.message_length])) {return}
    import_wait(&s)
    testing.expect(t,importer.status.ok,base.text_get(importer.status.message[:]))
    testing.expect(t,os.exists(fmt.tprintf("%s/hotel/Room/Room.scene",assets_root)),"its scene is a document of the project")
    testing.expect(t,!os.exists(fmt.tprintf("%s/hotel/Maps",assets_root)) && !os.exists(fmt.tprintf("%s/hotel/Meshes",assets_root)),"no source is copied into the assets")
}
