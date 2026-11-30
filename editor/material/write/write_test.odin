package write

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "mirai:asset"
import importer "mirai:cook/import"
import "mirai:cook/textures"
import "project:plugins/unreal/editor/kraken"
import material "project:plugins/unreal/editor/material"
import fx "project:plugins/unreal/editor/material/fixture"
import texture "project:plugins/unreal/editor/texture"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:std/serial"
import "mirai:store"

@(private="file")
temp_folder :: proc(name:string) -> string {
    directory,_:=os.temp_directory(context.temp_allocator)
    path:=fmt.tprintf("%s/mirai-unreal-material-%d-%s",directory,os.get_pid(),name)
    os.remove_all(path)
    os.make_directory_all(path)
    return path
}

@(private="file")
expression :: proc(p:^fx.Package,material_ref:i32,class,name:string,w:^fx.Writer) -> i32 {
    return fx.export(p,fx.class(p,"/Script/Engine",strings.concatenate({"MaterialExpression",class},context.temp_allocator)),material_ref,name,fx.finish(w))
}

@(private="file")
sample :: proc(p:^fx.Package,material_ref:i32,texture,sampler:string,uv:i32=0) -> i32 {
    w:=fx.writer(p)
    fx.object_put(&w,"Texture",fx.external(p,strings.concatenate({"/Game/T/",texture},context.temp_allocator),"/Script/Engine","Texture2D",texture))
    if sampler!="" {fx.enum_put(&w,"SamplerType","EMaterialSamplerType",sampler)}
    if uv!=0 {fx.input_put(&w,"Coordinates","ExpressionInput",{expression=uv})}
    return expression(p,material_ref,"TextureSample",texture,&w)
}

@(private="file")
RGB :: [4]bool{true,true,true,false}

// M_Still: an albedo texture as it is, roughness in the red of a mask
// texture (baked to green) and a normal map. M_Flow: the albedo moving, a
// program, with a roughness parameter.
@(private="file")
materials_package :: proc() -> []u8 {
    p:=fx.package_make()
    still:=fx.export(&p,fx.class(&p,"/Script/Engine","Material"),0,"M_Still",nil)
    albedo:=sample(&p,still,"T_Albedo","")
    mask:=sample(&p,still,"T_Mask","SAMPLERTYPE_Masks")
    normal:=sample(&p,still,"T_Normal","SAMPLERTYPE_Normal")
    w:=fx.writer(&p)
    fx.input_put(&w,"BaseColor","ColorMaterialInput",{expression=albedo,mask=RGB})
    fx.input_put(&w,"Roughness","ScalarMaterialInput",{expression=mask,mask={true,false,false,false}})
    fx.input_put(&w,"Normal","VectorMaterialInput",{expression=normal,mask=RGB})
    p.exports[0].data=fx.finish(&w)
    flow:=fx.export(&p,fx.class(&p,"/Script/Engine","Material"),0,"M_Flow",nil)
    pan:=fx.writer(&p)
    fx.float_put(&pan,"SpeedX",0.1)
    panner:=expression(&p,flow,"Panner","Pan",&pan)
    moving:=sample(&p,flow,"T_Albedo","",panner)
    gloss:=fx.writer(&p)
    fx.name_property_put(&gloss,"ParameterName","Gloss")
    fx.float_put(&gloss,"DefaultValue",0.2)
    gloss_value:=expression(&p,flow,"ScalarParameter","Gloss",&gloss)
    m:=fx.writer(&p)
    fx.input_put(&m,"BaseColor","ColorMaterialInput",{expression=moving,mask=RGB})
    fx.input_put(&m,"Roughness","ScalarMaterialInput",{expression=gloss_value})
    p.exports[flow-1].data=fx.finish(&m)
    return fx.package_bytes(&p,"/Game/M/M_Materials")
}

@(private="file")
texture_bytes :: proc(name,settings:string,srgb:bool) -> []u8 {
    pixels:=make([]u8,4*4*4,context.temp_allocator)
    for &v,i in pixels {v=u8(i*13)}
    return fx.texture_package(strings.concatenate({"/Game/T/",name},context.temp_allocator),name,pixels,4,4,settings,srgb)
}

@(private="file")
mat_read :: proc(t:^testing.T,types:^asset.Types,path:string,file:^asset.Asset) -> (view:asset.Material_View,ok:bool) {
    if !testing.expect_value(t,asset.asset_load(file,path,context.temp_allocator),asset.Error.None) {return}
    error:asset.Error
    view,error=asset.material_view(file,types)
    return view,testing.expect_value(t,error,asset.Error.None)
}

// materials_write as the one write of an import of source, into the project
// at root: its package in a store of root, its documents in its assets.
@(private="file")
import_materials :: proc(
    lib:^material.Library,translated:[]material.Translated_Material,source,root:string,
) -> (report:importer.Import_Report,error:importer.Error) {
    bytes,_:=os.read_entire_file(source,context.temp_allocator)
    s,opened:=store.open(fmt.tprintf("%s/.mirai/store",root))
    if opened!=.None {return {},importer.error_make(.Write,"the store of %s could not be opened: %v",root,opened)}
    defer store.close(&s)
    o:importer.Outputs
    if error=importer.outputs_begin(&o,source,"",u64(len(bytes)),base.hash64(bytes),importer.import_version(1),{root=root,store=&s,documents=fmt.tprintf("%s/assets",root)});error.code!=.None {return}
    _,error=materials_write(lib,translated,&o,"",allocator=context.temp_allocator)
    if error.code!=.None {
        _,_=importer.outputs_end(&o,true)
        return
    }
    return importer.outputs_end(&o,false)
}

@(private="file")
written_find :: proc(report:^importer.Import_Report,name:string,kind:asset.Fourcc) -> ^importer.Written {
    for &w in report.assets {if w.name==name && w.kind==kind {return &w}}
    return nil
}

// Materials are written as .mat with their images as .tex; a texture read
// as it is is one .tex for every material that reads it. Generated source is
// stored by address and its parameters are in the material. Importing
// again keeps a parameter value changed after the import.
@(test)
translated_materials_are_written_with_their_images_and_programs :: proc(t:^testing.T) {
    folder:=temp_folder("write")
    defer os.remove_all(folder)
    m:=project.manifest_default("Materials")
    project.manifest_write(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
    os.make_directory_all(fmt.tprintf("%s/assets",folder))
    source,_:=filepath.join({folder,"assets","M_Materials.uasset"},context.temp_allocator)
    bytes:=materials_package()
    testing.expect_value(t,serial.file_write_atomic(source,bytes),serial.File_Error.None)
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Materials",bytes)
    material.library_add(&lib,"/Game/T/T_Albedo",texture_bytes("T_Albedo","TC_Default",true))
    material.library_add(&lib,"/Game/T/T_Mask",texture_bytes("T_Mask","TC_Masks",false))
    material.library_add(&lib,"/Game/T/T_Normal",texture_bytes("T_Normal","TC_Normalmap",false))
    translated:[2]material.Translated_Material
    for name,i in ([2]string{"M_Still","M_Flow"}) {
        object,found:=material.object_find(&lib,strings.concatenate({"/Game/M/M_Materials.",name},context.temp_allocator))
        if !testing.expect(t,found) {return}
        error:material.Error
        translated[i],error=material.translate(&lib,object)
        if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
    }
    defer for &tr in translated {material.translated_destroy(&tr)}
    testing.expect(t,material.translated_is_standard(&translated[0]) && !material.translated_is_standard(&translated[1]))
    report,error:=import_materials(&lib,translated[:],source,folder)
    if !testing.expect_value(t,error.code,importer.Error_Code.None) {return}
    defer importer.report_destroy(&report)
    albedo:=written_find(&report,"Albedo",asset.KIND_TEXTURE)
    baked:=written_find(&report,"Still_MetallicRoughness",asset.KIND_TEXTURE)
    normal:=written_find(&report,"Normal",asset.KIND_TEXTURE)
    if !testing.expect(t,albedo!=nil && baked!=nil && normal!=nil) {return}
    textures:=0
    for w in report.assets {if w.kind==asset.KIND_TEXTURE {textures+=1}}
    testing.expect_value(t,textures,3)
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    still_file,flow_file:asset.Asset
    still,still_ok:=mat_read(t,&types,written_find(&report,"Still",asset.KIND_MATERIAL).path,&still_file)
    if !still_ok {return}
    maps:=asset.material_maps(&still.info.maps)
    testing.expect_value(t,maps[.Base_Color].texture,albedo.id)
    testing.expect_value(t,maps[.Metallic_Roughness].texture,baked.id)
    testing.expect_value(t,maps[.Normal].texture,normal.id)
    flow,flow_ok:=mat_read(t,&types,written_find(&report,"Flow",asset.KIND_MATERIAL).path,&flow_file)
    if !flow_ok {return}
    program:=base.text_get(flow.info.program[:])
    address,generated:=asset.generated_program_address(program)
    if !testing.expect(t,generated) {return}
    if testing.expect_value(t,len(report.programs),1) {
        testing.expect_value(t,report.programs[0],program)
    }
    s,opened:=store.open(fmt.tprintf("%s/.mirai/store",folder),context.temp_allocator)
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&s)
    object,read_error:=store.object_open(&s,address)
    if !testing.expect_value(t,read_error,store.Error.None) {return}
    defer store.object_close(&object)
    written_source:=make([]u8,int(store.object_size(&object)),context.temp_allocator)
    testing.expect_value(t,store.object_read(&object,0,written_source),store.Error.None)
    testing.expect_value(t,string(written_source),translated[1].program.source)
    testing.expect(t,!os.exists(fmt.tprintf("%s/shaders",folder)))
    if !testing.expect_value(t,len(flow.parameters),2) {return}
    testing.expect(t,flow.parameters[0].kind==.Texture && flow.parameters[0].texture==albedo.id)
    testing.expect_value(t,flow.parameters[1].value[0],f64(f32(0.2)))
    testing.expect_value(t,len(flow.imported_parameters),2)

    // A person changes Gloss after the import; importing again keeps it.
    changed:=make([]asset.Material_Parameter,len(flow.parameters),context.temp_allocator)
    copy(changed,flow.parameters)
    changed[1].value[0]=0.9
    flow_path:=written_find(&report,"Flow",asset.KIND_MATERIAL).path
    info:=flow.info^
    imported:=flow.imported^
    imported_parameters:=make([]asset.Material_Parameter,len(flow.imported_parameters),context.temp_allocator)
    copy(imported_parameters,flow.imported_parameters)
    desc:=asset.Material_Desc{id=flow_file.blob.header.id,owner=flow_file.blob.header.owner,info=info,imported=&imported,
        parameters=changed,imported_parameters=imported_parameters,source=flow.source}
    asset.asset_close(&flow_file)
    asset.asset_close(&still_file)
    testing.expect_value(t,asset.material_save(flow_path,&types,desc),asset.Error.None)
    again,again_error:=import_materials(&lib,translated[:],source,folder)
    if !testing.expect_value(t,again_error.code,importer.Error_Code.None) {return}
    defer importer.report_destroy(&again)
    reread,reread_ok:=mat_read(t,&types,flow_path,&flow_file)
    if !reread_ok {return}
    defer asset.asset_close(&flow_file)
    testing.expect_value(t,len(reread.parameters),2)
    testing.expect_value(t,reread.parameters[1].value[0],0.9)
    testing.expect_value(t,reread.imported_parameters[1].value[0],f64(f32(0.2)))
}

// Masked leaves whose albedo moves, a program, with the opacity mask in the
// alpha of the albedo (M_Alpha), in the red of a mask texture at doubled
// coordinates times two (M_Red), in that alpha moving too (M_Moving), or in
// the still alpha times that of the vertex colors (M_Faded).
@(private="file")
leaves_package :: proc() -> []u8 {
    p:=fx.package_make()
    names:=[4]string{"M_Alpha","M_Red","M_Moving","M_Faded"}
    for name,i in names {
        leaf:=fx.export(&p,fx.class(&p,"/Script/Engine","Material"),0,name,nil)
        pan:=fx.writer(&p)
        fx.float_put(&pan,"SpeedX",0.1)
        panner:=expression(&p,leaf,"Panner","Pan",&pan)
        moving:=sample(&p,leaf,"T_Albedo","",panner)
        m:=fx.writer(&p)
        fx.enum_put(&m,"BlendMode","EBlendMode","BLEND_Masked")
        fx.float_put(&m,"OpacityMaskClipValue",0.5)
        fx.input_put(&m,"BaseColor","ColorMaterialInput",{expression=moving,mask=RGB})
        switch i {
        case 0:
            still:=sample(&p,leaf,"T_Albedo","")
            fx.input_put(&m,"OpacityMask","ScalarMaterialInput",{expression=still,mask={false,false,false,true}})
        case 1:
            uv:=fx.writer(&p)
            fx.float_put(&uv,"UTiling",2)
            fx.float_put(&uv,"VTiling",2)
            coordinates:=expression(&p,leaf,"TextureCoordinate","UV",&uv)
            red:=sample(&p,leaf,"T_Mask","SAMPLERTYPE_Masks",coordinates)
            twice:=fx.writer(&p)
            fx.input_put(&twice,"A","ExpressionInput",{expression=red,mask={true,false,false,false}})
            fx.float_put(&twice,"ConstB",2)
            fx.input_put(&m,"OpacityMask","ScalarMaterialInput",{expression=expression(&p,leaf,"Multiply","Twice",&twice)})
        case 2:
            fx.input_put(&m,"OpacityMask","ScalarMaterialInput",{expression=moving,mask={false,false,false,true}})
        case 3:
            still:=sample(&p,leaf,"T_Albedo","")
            colors:=fx.writer(&p)
            faded:=fx.writer(&p)
            fx.input_put(&faded,"A","ExpressionInput",{expression=expression(&p,leaf,"VertexColor","Colors",&colors),mask={false,false,false,true}})
            fx.input_put(&faded,"B","ExpressionInput",{expression=still,mask={false,false,false,true}})
            fx.input_put(&m,"OpacityMask","ScalarMaterialInput",{expression=expression(&p,leaf,"Multiply","Faded",&faded)})
        }
        p.exports[leaf-1].data=fx.finish(&m)
    }
    return fx.package_bytes(&p,"/Game/M/M_Leaves")
}

// A masked material with a program is cut by its mask map, never by its
// program, when its opacity mask is a texture at a uv set of the mesh: the
// texture itself when it is its alpha, else that alpha baked, with the map
// and the cutoff over the constant that multiplies it. The vertex color
// alpha that multiplies it is left out with a warning; any other mask (one
// that moves, as a fire) is drawn blended, its program covering whole where
// the mask reaches the cutoff, and the import says why.
@(test)
the_mask_of_a_masked_program_is_its_mask_map_when_it_is_a_texture_at_a_uv_set :: proc(t:^testing.T) {
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Leaves",leaves_package())
    material.library_add(&lib,"/Game/T/T_Albedo",texture_bytes("T_Albedo","TC_Default",true))
    material.library_add(&lib,"/Game/T/T_Mask",texture_bytes("T_Mask","TC_Masks",false))
    b:Builder
    builder_init(&b,&lib)
    defer builder_destroy(&b)
    r:importer.Reader
    r.out=context.temp_allocator
    r.materials.allocator,r.images.allocator,r.warnings.allocator=context.temp_allocator,context.temp_allocator,context.temp_allocator
    r.image_rows.allocator,r.material_names.allocator=context.temp_allocator,context.temp_allocator
    Case :: struct {name:string,given:bool,scale:[2]f32,cutoff:f32,warned:string}
    cases:=[]Case{{"M_Alpha",true,{1,1},0.5,""},{"M_Red",true,{2,2},0.25,""},{"M_Moving",false,{},0,"Time"},{"M_Faded",true,{1,1},0.5,"vertex color alpha"}}
    for c,i in cases {
        object,found:=material.object_find(&lib,strings.concatenate({"/Game/M/M_Leaves.",c.name},context.temp_allocator))
        if !testing.expect(t,found) {return}
        translated,error:=material.translate(&lib,object)
        if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
        defer material.translated_destroy(&translated)
        if !testing.expectf(t,!material.translated_is_standard(&translated) && translated.info.alpha_mode==(asset.Alpha_Mode.Mask if c.given else .Blend),"%s is a program, masked or blended: %v",c.name,translated.info.alpha_mode) {continue}
        warned:=len(r.warnings)
        row:=reader_material(&r,&b,&translated,i)
        imported:=r.materials[row]
        said:=c.warned==""
        for w in r.warnings[warned:] {said||=strings.contains(w,c.warned)}
        testing.expectf(t,said,"%s says what it leaves out (%s): %v",c.name,c.warned,r.warnings[warned:])
        testing.expectf(t,strings.contains(translated.program.source,"s.alpha=")!=c.given && (c.given || strings.contains(translated.program.source,"step(")),"%s: its program sets alpha only to cover a blended cut: %s",c.name,translated.program.source)
        image_row:=imported.images[.Mask]
        if !testing.expectf(t,(image_row>=0)==c.given,"%s has a mask map: %v",c.name,image_row>=0) {continue}
        if !c.given {continue}
        mapping:=imported.info.maps.mask
        testing.expectf(t,imported.info.alpha_mode==.Mask && mapping.scale==c.scale && mapping.uv_set==0 && abs(imported.info.alpha_cutoff/imported.info.opacity-c.cutoff)<1e-6,"%s: %v cut at %v",c.name,mapping,imported.info.alpha_cutoff)
        image:=r.images[image_row]
        if c.name!="M_Red" {
            testing.expectf(t,slice.contains(imported.parameter_images,image_row),"%s: its mask is the albedo the program reads",c.name)
            continue
        }
        // The red of the mask, as Unreal's sampler reads it, in the alpha of the bake.
        made,ok:=image.make(image.data,context.temp_allocator,{})
        red:=source_pixels(&b,"/Game/T/T_Mask",nil)
        if !testing.expect(t,ok && red!=nil && made.width==red.width && made.height==red.height) {continue}
        for texel,k in red.texels {
            testing.expectf(t,made.texels[k*4+3]==u8(texel.r*255+0.5),"%s: texel %d of the mask",c.name,k)
        }
    }
}

// A map baked from the graph is made when its texture is built, from its
// recipe: building the material decodes no texture, and the texels are those
// of baking it from the decoded textures.
@(test)
a_baked_map_is_made_from_its_recipe_with_the_texels_of_the_bake :: proc(t:^testing.T) {
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Materials",materials_package())
    material.library_add(&lib,"/Game/T/T_Albedo",texture_bytes("T_Albedo","TC_Default",true))
    material.library_add(&lib,"/Game/T/T_Mask",texture_bytes("T_Mask","TC_Masks",false))
    material.library_add(&lib,"/Game/T/T_Normal",texture_bytes("T_Normal","TC_Normalmap",false))
    object,found:=material.object_find(&lib,"/Game/M/M_Materials.M_Still")
    if !testing.expect(t,found) {return}
    translated,error:=material.translate(&lib,object)
    if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
    defer material.translated_destroy(&translated)
    b:Builder
    builder_init(&b,&lib)
    defer builder_destroy(&b)
    built:=material_build(&b,&translated)
    image:=b.images[b.keys[built.images[.Metallic_Roughness]]]
    if !testing.expect(t,image.make==bake_made && len(image.data)>0 && image.made.width==0,"the bake is a recipe") {return}
    for _,source in b.sources {testing.expect(t,!source.decoded,"no texture is decoded to build the material")}
    made,ok:=bake_made(image.data,context.temp_allocator,{})
    if !testing.expect(t,ok) {return}
    pixels:=make([]^material.Pixels,len(translated.graph.textures),context.temp_allocator)
    for &ref,i in translated.graph.textures {pixels[i]=source_pixels(&b,ref.path,nil)}
    texels,width,height,_,_:=material.image_bake(&translated.graph,translated.images[.Metallic_Roughness],{},pixels,false,context.temp_allocator)
    testing.expect(t,made.width==width && made.height==height && string(made.texels)==string(texels),"the texels of the bake")
    js:jobs.Job_System
    if testing.expect(t,jobs.system_init(&js,{threads=3,allocator=context.allocator})) {
        defer jobs.system_destroy(&js)
        on_jobs,jobs_ok:=bake_made(image.data,context.temp_allocator,{system=&js})
        testing.expect(t,jobs_ok && string(on_jobs.texels)==string(made.texels),"baked on jobs, the same texels")
    }
    _,refused:=bake_made(image.data[:len(image.data)-1],context.temp_allocator,{})
    testing.expect(t,!refused,"a recipe cut short is no recipe")
}

// Users of a builder with a lock build their materials on threads of their
// own, decoding textures without holding it: each texture is decoded once,
// and the images are those of a builder of one user.
@(test)
a_builder_shared_by_threads_decodes_each_texture_once_and_gives_the_images_of_one_user :: proc(t:^testing.T) {
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Materials",materials_package())
    material.library_add(&lib,"/Game/T/T_Albedo",texture_bytes("T_Albedo","TC_Default",true))
    material.library_add(&lib,"/Game/T/T_Mask",texture_bytes("T_Mask","TC_Masks",false))
    material.library_add(&lib,"/Game/T/T_Normal",texture_bytes("T_Normal","TC_Normalmap",false))
    translated:[2]material.Translated_Material
    for name,i in ([2]string{"M_Still","M_Flow"}) {
        object,found:=material.object_find(&lib,strings.concatenate({"/Game/M/M_Materials.",name},context.temp_allocator))
        if !testing.expect(t,found) {return}
        error:material.Error
        translated[i],error=material.translate(&lib,object)
        if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
    }
    defer for &tr in translated {material.translated_destroy(&tr)}

    alone_arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&alone_arena)
    defer mem.dynamic_arena_destroy(&alone_arena)
    alone:Builder
    builder_init(&alone,&lib,mem.dynamic_arena_allocator(&alone_arena))
    expected:[2]Built_Material
    for &tr,i in translated {expected[i]=material_build(&alone,&tr)}

    shared_arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&shared_arena)
    defer mem.dynamic_arena_destroy(&shared_arena)
    lock:sync.Mutex
    shared:Builder
    builder_init(&shared,&lib,mem.dynamic_arena_allocator(&shared_arena),&lock)
    User :: struct {b:^Builder,lock:^sync.Mutex,t:^material.Translated_Material,built:Built_Material}
    users:[8]User
    threads:[8]^thread.Thread
    for &u,i in users {
        u={b=&shared,lock=&lock,t=&translated[i%2]}
        threads[i]=thread.create_and_start_with_poly_data(&u,proc(u:^User) {
            decoder,_:=kraken.decoder_make()
            defer kraken.decoder_destroy(&decoder)
            sync.mutex_lock(u.lock)
            u.built=material_build(u.b,u.t,&decoder)
            sync.mutex_unlock(u.lock)
        })
    }
    // What the builder holds may be let go while they run, once nobody is outside.
    sync.mutex_lock(&lock)
    builder_settle(&shared)
    testing.expect_value(t,shared.outside,0)
    sync.mutex_unlock(&lock)
    for th in threads {thread.join(th);thread.destroy(th)}
    testing.expect_value(t,len(shared.sources),len(alone.sources))
    testing.expect_value(t,shared.outside,0)
    for _,source in shared.sources {testing.expect(t,source.ok && !source.pending)}
    for u,i in users {
        want:=expected[i%2]
        for key,kind in want.images {
            testing.expectf(t,u.built.images[kind]==key && u.built.image_names[kind]==want.image_names[kind],"%v: %s %s",kind,u.built.images[kind],key)
            if key=="" {continue}
            a,b:=alone.images[alone.keys[key]],shared.images[shared.keys[key]]
            testing.expect(t,string(a.made.texels)==string(b.made.texels) && string(a.data)==string(b.data))
        }
    }
}

// A builder with a budget lets go of what it holds when it holds more and
// nobody is outside; one without, never.
@(test)
a_builder_lets_go_of_its_images_over_its_budget_when_nobody_is_outside :: proc(t:^testing.T) {
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Materials",materials_package())
    material.library_add(&lib,"/Game/T/T_Albedo",texture_bytes("T_Albedo","TC_Default",true))
    material.library_add(&lib,"/Game/T/T_Mask",texture_bytes("T_Mask","TC_Masks",false))
    material.library_add(&lib,"/Game/T/T_Normal",texture_bytes("T_Normal","TC_Normalmap",false))
    object,found:=material.object_find(&lib,"/Game/M/M_Materials.M_Still")
    if !testing.expect(t,found) {return}
    translated,error:=material.translate(&lib,object)
    if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
    defer material.translated_destroy(&translated)
    for budget in ([2]int{0,1}) {
        lock:sync.Mutex
        b:Builder
        builder_init(&b,&lib,context.allocator,&lock,budget)
        defer builder_destroy(&b)
        sync.mutex_lock(&lock)
        _=material_build(&b,&translated)
        if !testing.expect(t,len(b.sources)>0) {sync.mutex_unlock(&lock);return}
        b.outside=1
        builder_room(&b)
        testing.expect(t,len(b.sources)>0,"what users outside hold stays")
        b.outside=0
        builder_room(&b)
        testing.expectf(t,(len(b.sources)==0)==(budget==1),"budget %v",budget)
        sync.mutex_unlock(&lock)
    }
}

// M_<i> shows the texture T_<i>, for i under count.
@(private="file")
many_package :: proc(count:int) -> []u8 {
    p:=fx.package_make()
    for i in 0..<count {
        m:=fx.export(&p,fx.class(&p,"/Script/Engine","Material"),0,fmt.tprintf("M_%d",i),nil)
        albedo:=sample(&p,m,fmt.tprintf("T_%d",i),"")
        w:=fx.writer(&p)
        fx.input_put(&w,"BaseColor","ColorMaterialInput",{expression=albedo,mask=RGB})
        p.exports[m-1].data=fx.finish(&w)
    }
    return fx.package_bytes(&p,"/Game/M/M_Many")
}

// A builder the materials of an import share holds at most its budget before
// each material, however many textures the materials before it read; one
// without a budget holds them all.
@(test)
a_builder_holds_its_budget_whatever_the_number_of_materials :: proc(t:^testing.T) {
    COUNT :: 24
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Many",many_package(COUNT))
    for i in 0..<COUNT {
        name:=fmt.tprintf("T_%d",i)
        material.library_add(&lib,fmt.tprintf("/Game/T/%s",name),texture_bytes(name,"TC_Default",true))
    }
    translated:[COUNT]material.Translated_Material
    for &tr,i in translated {
        object,found:=material.object_find(&lib,fmt.tprintf("/Game/M/M_Many.M_%d",i))
        if !testing.expect(t,found) {return}
        error:material.Error
        tr,error=material.translate(&lib,object)
        if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
    }
    defer for &tr in translated {material.translated_destroy(&tr)}
    // What one material leaves in a builder: the textures are alike.
    one:=0
    {
        b:Builder
        builder_init(&b,&lib)
        defer builder_destroy(&b)
        _=material_build(&b,&translated[0])
        one=builder_bytes(&b)
    }
    if !testing.expect(t,one>0) {return}
    for budget in ([2]int{0,3*one}) {
        b:Builder
        builder_init(&b,&lib,context.allocator,nil,budget)
        defer builder_destroy(&b)
        most:=0
        for &tr in translated {
            builder_room(&b)
            most=max(most,builder_bytes(&b))
            m:=material_build(&b,&tr)
            testing.expect(t,m.images[.Base_Color]!="","the material keeps its texture")
        }
        held:=builder_bytes(&b)
        if budget==0 {
            testing.expect_value(t,held,COUNT*one)
        } else {
            testing.expectf(t,most<=budget && held<=budget+one,"budget %d: %d held before a material, %d at the end",budget,most,held)
        }
    }
}

// The table of the textures an import built holds at most its budget, the
// last texture kept among them; one without a budget holds every one.
@(test)
an_import_keeps_the_textures_it_built_within_its_budget :: proc(t:^testing.T) {
    COUNT :: 6
    options:importer.Import_Options
    options.textures=.Uncompressed
    models:[COUNT]importer.Imported_Model
    for &m,i in models {
        texels:=make([]u8,16*16*4,context.temp_allocator)
        for &v,j in texels {v=u8(j*7+i*31)}
        m.images=slice.clone([]importer.Imported_Image{{name=fmt.tprintf("T_%d",i),made=textures.rgba8(texels,16,16),srgb=true}},context.temp_allocator)
        importer.model_cook(&m,options)
        if !testing.expect(t,m.images[0].cooked!=nil && m.images[0].cooked.error==.None) {return}
    }
    defer for &m in models {importer.model_cooked_destroy(&m)}
    one:=0
    for level in models[0].images[0].cooked.built.mips {one+=len(level)}
    for budget in ([2]int{0,2*one}) {
        once:Built_Textures
        built_init(&once,context.allocator,budget)
        defer built_destroy(&once)
        for &m,i in models {
            built_keep(&once,&m,options)
            if budget==0 {
                testing.expect_value(t,len(once.by_key),i+1)
            } else {
                testing.expectf(t,once.bytes<=budget && len(once.by_key)>=1,"%d bytes held of %d",once.bytes,budget)
            }
        }
        // The last one kept is taken by the next model that has it.
        again:=importer.Imported_Model{images=slice.clone(models[COUNT-1].images,context.temp_allocator)}
        again.images[0].cooked=nil
        built_take(&once,&again,options)
        testing.expect(t,again.images[0].cooked!=nil,"the last texture kept is a copy")
        importer.model_cooked_destroy(&again)
    }
}

// Gives what parent gives for the first left allocations, and then nothing.
@(private="file")
Failing :: struct {left:int,parent:mem.Allocator}

@(private="file")
failing_proc :: proc(data:rawptr,mode:mem.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,mem.Allocator_Error) {
    f:=(^Failing)(data)
    #partial switch mode {
    case .Alloc,.Alloc_Non_Zeroed,.Resize,.Resize_Non_Zeroed:
        if f.left<=0 {return nil,.Out_Of_Memory}
        f.left-=1
    }
    return f.parent.procedure(f.parent.data,mode,size,alignment,old_memory,old_size,loc)
}

// However early the memory runs out, materials_write fails saying so, the
// materials named when it is what it makes itself, instead of reading past
// what it could not make; with enough, it writes them.
@(test)
materials_write_out_of_memory_is_an_error_that_names_the_material :: proc(t:^testing.T) {
    folder:=temp_folder("short")
    defer os.remove_all(folder)
    m:=project.manifest_default("Materials")
    project.manifest_write(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
    os.make_directory_all(fmt.tprintf("%s/assets",folder))
    source,_:=filepath.join({folder,"assets","M_Materials.uasset"},context.temp_allocator)
    bytes:=materials_package()
    testing.expect_value(t,serial.file_write_atomic(source,bytes),serial.File_Error.None)
    lib:material.Library
    material.library_init(&lib,nil)
    defer material.library_destroy(&lib)
    material.library_add(&lib,"/Game/M/M_Materials",bytes)
    material.library_add(&lib,"/Game/T/T_Albedo",texture_bytes("T_Albedo","TC_Default",true))
    material.library_add(&lib,"/Game/T/T_Mask",texture_bytes("T_Mask","TC_Masks",false))
    material.library_add(&lib,"/Game/T/T_Normal",texture_bytes("T_Normal","TC_Normalmap",false))
    translated:[2]material.Translated_Material
    for name,i in ([2]string{"M_Still","M_Flow"}) {
        object,found:=material.object_find(&lib,strings.concatenate({"/Game/M/M_Materials.",name},context.temp_allocator))
        if !testing.expect(t,found) {return}
        error:material.Error
        translated[i],error=material.translate(&lib,object)
        if !testing.expect_value(t,error.code,material.Error_Code.None) {return}
    }
    defer for &tr in translated {material.translated_destroy(&tr)}
    // The builder of a level is shared and has its own memory.
    b:Builder
    builder_init(&b,&lib)
    defer builder_destroy(&b)
    s,opened:=store.open(fmt.tprintf("%s/.mirai/store",folder))
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&s)
    written:=false
    for allowed in ([?]int{0,1,2,3,4,6,8,12,16,1<<30}) {
        o:importer.Outputs
        begun:=importer.outputs_begin(&o,source,"",u64(len(bytes)),base.hash64(bytes),importer.import_version(1),{root=folder,store=&s,documents=fmt.tprintf("%s/assets",folder)})
        if !testing.expect_value(t,begun.code,importer.Error_Code.None) {return}
        failing:=Failing{left=allowed,parent=context.allocator}
        report:importer.Import_Report
        error:importer.Error
        {
            context.allocator={failing_proc,&failing}
            report,error=materials_write(&lib,translated[:],&o,"",allocator=context.temp_allocator,shared=&b)
        }
        if error.code!=.None {
            said:=strings.to_lower(error.message,context.temp_allocator)
            testing.expectf(t,error.code==.Write && (strings.contains(said,"out of memory") || strings.contains(said,"out_of_memory")),"%d allocations: %s",allowed,error.message)
            testing.expectf(t,allowed>0 || strings.contains(error.message,"M_Still"),"what it could not make names the material: %s",error.message)
            _,_=importer.outputs_end(&o,true)
            continue
        }
        testing.expectf(t,len(report.material_ids)==2,"%d allocations: %v",allowed,report.material_ids)
        ended,end_error:=importer.outputs_end(&o,false)
        testing.expect_value(t,end_error.code,importer.Error_Code.None)
        importer.report_destroy(&ended)
        written=allowed==1<<30
    }
    testing.expect(t,written,"with enough memory the materials are written")
}

// An image built for one model is a copy for the next model that has it,
// with the same options, and is not built again.
@(test)
an_import_builds_each_texture_once :: proc(t:^testing.T) {
    texels:=make([]u8,16*16*4,context.temp_allocator)
    for &v,i in texels {v=u8(i*7)}
    image:=importer.Imported_Image{name="T",made=textures.rgba8(texels,16,16),srgb=true}
    once:Built_Textures
    built_init(&once,context.allocator)
    defer built_destroy(&once)
    first:=importer.Imported_Model{images=slice.clone([]importer.Imported_Image{image},context.temp_allocator)}
    importer.model_cook(&first,{})
    defer importer.model_cooked_destroy(&first)
    if !testing.expect(t,first.images[0].cooked!=nil && first.images[0].cooked.error==.None) {return}
    built_keep(&once,&first,{})
    // Another cutoff is another texture.
    cut:=image
    cut.alpha_cutoff=0.5
    second:=importer.Imported_Model{images=slice.clone([]importer.Imported_Image{image,cut},context.temp_allocator)}
    defer importer.model_cooked_destroy(&second)
    built_take(&once,&second,{})
    taken:=second.images[0].cooked
    if !testing.expect(t,taken!=nil && second.images[1].cooked==nil) {return}
    importer.model_cook(&second,{})
    testing.expect(t,second.images[0].cooked==taken,"the copy is taken as built")
    a,b:=first.images[0].cooked.built,taken.built
    testing.expect(t,len(a.mips)==len(b.mips) && a.format==b.format && a.width==b.width)
    for level,i in a.mips {testing.expect(t,slice.equal(level,b.mips[i]))}
}

// The pixels of a texture, read with an allocator out of memory, are refused,
// never written past what was not made; with memory they are read.
@(test)
pixels_without_memory_are_refused :: proc(t:^testing.T) {
    texels:=make([]u8,4*4*4,context.temp_allocator)
    for &v,i in texels {v=u8(i)}
    source:=textures.rgba8(texels,4,4)
    for usage in texture.Usage {
        buffer:=make([]u8,64,context.temp_allocator)
        arena:mem.Arena
        mem.arena_init(&arena,buffer)
        _,ok:=pixels_of(&source,usage,mem.arena_allocator(&arena))
        testing.expectf(t,!ok,"%v: 16 pixels do not fit in 64 bytes",usage)
        pixels,read:=pixels_of(&source,usage,context.temp_allocator)
        testing.expectf(t,read && len(pixels.texels)==16 && pixels.width==4,"%v: with memory they are read",usage)
    }
}
