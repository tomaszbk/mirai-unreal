package unreal_vfx_editor

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "mirai:core"
import "project:plugins/unreal/editor/level"
import unreal "project:plugins/unreal/editor/package"
import unreal_scene "project:plugins/unreal/editor/scene"
import "project:plugins/unreal/editor/material"
import "mirai:std/base"
import mm "mirai:std/math"
import vfx "plugins:vfx/runtime"
import "plugins:vfx/runtime/effect"

// The particle systems of an Unreal level, Cascade (Emitter actors) and
// Niagara (NiagaraActor): each emitter of a system is a .particle in
// levels/<map>/, written once for every actor that shows the system, and an
// actor is an entity with a Particle_Emitter, or a group with one entity for
// each emitter. What Mirai's effects say otherwise, or what the package keeps
// only in the graphs of Niagara's scripts, is a warning of the effect.
@(storage)
Vfx_Unreal :: struct {provider:unreal_scene.Translator_Provider}

vfx_unreal_default :: proc() -> (v:Vfx_Unreal) {
    // One translator for each class of actor: the import counts what each translates.
    v.provider.count=3
    v.provider.translators[0]={classes={0="Emitter"},translate=particles_translate}
    v.provider.translators[1]={classes={0="NiagaraActor"},translate=particles_translate}
    v.provider.translators[2]={classes={0="ParticleSystemComponent",1="NiagaraComponent"},component=particles_component}
    return
}

// An emitter of a system, read: the values of its .particle, those of its
// Vfx program and whether its cycle starts again.
Unreal_Emitter :: struct {
    name:string,
    info:effect.Particle_Info,
    parameters:[]effect.Particle_Parameter,
    loop:bool,
    grids:[]Unreal_Grid,       // that its program reads, placed with it
    bindings:[]Unreal_Binding, // the emitters of the system its program reads
    source:^Niagara_Source,    // the compilation its scripts keep; nil without one
    handle:int,                // of a Niagara emitter, its handle among those of its system: its Engine.Emitter.ID
}

UNREAL_EMITTERS_MAX :: 16 // of a system that are translated

// Unreal's centimetres in metres.
CENTIMETRE :: f32(0.01)

@(private)
particles_translate :: proc(c:^unreal_scene.Context,actors:[]int) -> int {
    unreal_scene.zone(c,"vfx.translate")
    d:=c.d
    written:=particles_import(c)
    if written==nil {return 0}
    translated:=0
    for a in actors {
        root:=d.actors[a].root
        if root<0 {continue}
        niagara:=level.actor_native_class(d,a).name=="NiagaraActor"
        if particles_place(c,a,root,niagara,0,&written.systems,&written.index) {translated+=1}
        if c.failed {break}
    }
    return translated
}

// A particle system component of another actor (a Blueprint): its emitters
// on the entity the scene made of it.
@(private)
particles_component :: proc(c:^unreal_scene.Context,a,k:int,e:base.Entity_Id) {
    unreal_scene.zone(c,"vfx.component")
    if written:=particles_import(c);written!=nil {
        particles_place(c,a,k,c.d.components[k].class.name=="NiagaraComponent",e,&written.systems,&written.index)
    }
}

// The systems an import wrote, by path, and the index of its next effect:
// one for the actors and the components of every Blueprint that show them.
@(private)
Particles_Import :: struct {
    systems:map[string]Particles_Written,
    index:int,
    motions:map[level.Ref]base.Asset_Id, // the textures of motion vectors written; a zero id for one that could not be
}

// The Particles_Import of the import of c; nil without memory for it.
@(private)
particles_import :: proc(c:^unreal_scene.Context) -> ^Particles_Import {
    if kept,found:=c.kept[PARTICLES_KEPT];found {return (^Particles_Import)(kept)}
    written:=new(Particles_Import,context.temp_allocator)
    if written==nil {return nil}
    written.systems=make(map[string]Particles_Written,context.temp_allocator)
    written.motions=make(map[level.Ref]base.Asset_Id,context.temp_allocator)
    c.kept[PARTICLES_KEPT]=written
    return written
}

@(private)
PARTICLES_KEPT :: "vfx.particles"

// The effects of the emitters of a system, written once for every component that shows it.
@(private)
Particles_Written :: struct {
    ids:[UNREAL_EMITTERS_MAX]base.Asset_Id,loops:[UNREAL_EMITTERS_MAX]bool,names:[UNREAL_EMITTERS_MAX]string,count:int,
    grids:[UNREAL_EMITTERS_MAX][]Unreal_Grid,bindings:[UNREAL_EMITTERS_MAX][]Unreal_Binding,
}

// The system component k of actor a shows: its emitters on entity e, or on
// an entity of the actor made where it is when e is 0.
@(private)
particles_place :: proc(c:^unreal_scene.Context,a,k:int,niagara:bool,e:base.Entity_Id,systems:^map[string]Particles_Written,index:^int) -> bool {
    d:=c.d
    e:=e
    label:=d.actors[a].label
    ref:=d.components[k].ref
    property:="Asset" if niagara else "Template"
    path:=level.path_of(d,ref,property)
    system,found:=object_at(d,ref,property)
    if !found {
        unreal_scene.warn(c,"%s: it shows no particle system",label)
        return false
    }
    written,seen:=systems[path]
    if !seen {
        name:=unreal.asset_name(path[strings.last_index_byte(path,'.')+1:])
        emitters:=niagara_system(c,system,label,name) if niagara else cascade_system(c,system,label)
        for &emitter in emitters {
            if written.count==UNREAL_EMITTERS_MAX {
                unreal_scene.warn(c,"%s: only its first %d emitters are translated",name,UNREAL_EMITTERS_MAX)
                break
            }
            part:=name if len(emitters)==1 else fmt.tprintf("%s %s",name,emitter.name)
            id,file,info:=unreal_scene.asset_place(c,effect.PARTICLE_KIND,part,index^,effect.PARTICLE_EXTENSION)
            index^+=1
            bytes,error:=effect.particle_bytes(c.types,{id=id,info=emitter.info,parameters=emitter.parameters,source=&info})
            if error!=.None {
                unreal_scene.warn(c,"%s: its effect does not validate (%v): %s",part,error,effect.particle_validate({info=emitter.info}).message)
                continue
            }
            defer delete(bytes)
            if !unreal_scene.asset_write(c,id,part,file,bytes) {continue}
            written.ids[written.count],written.loops[written.count],written.names[written.count]=id,emitter.loop,emitter.name
            written.grids[written.count],written.bindings[written.count]=emitter.grids,emitter.bindings
            written.count+=1
        }
        systems[path]=written
    }
    if written.count==0 {return false}
    active,_:=level.bool_of(d,ref,"bAutoActivate",true)
    key:=unreal_scene.actor_key(c,a)
    if e!=0 {
        key=fmt.tprintf("%s|%s",key,d.components[k].name)
    } else {
        world,_,world_error:=level.actor_world(d,a)
        if world_error.code!=.None {return false}
        made:bool
        e,made=unreal_scene.entity_make(c,0,key,label,world)
        if !made {return false}
    }
    targets:[UNREAL_EMITTERS_MAX]base.Entity_Id
    for i in 0..<written.count {
        shown:=vfx.Particle_Emitter{particle=written.ids[i],active=active,loop=written.loops[i],preview=true}
        target:=e
        if written.count>1 {
            child,child_made:=unreal_scene.entity_make(c,e,fmt.tprintf("%s/%d",key,i),written.names[i],mm.TRANSFORM_IDENTITY)
            if !child_made {return false}
            target=child
        }
        targets[i]=target
        if !unreal_scene.component_set(c,target,"Particle_Emitter",&shown) {return false}
    }
    // The render targets the component gives the parameters of its system: a
    // grid that writes one is a texture of the world, which materials read by UV.
    textures:map[string]string
    if niagara {textures=niagara_component_textures(d,ref)}
    // The grids each program reads, one entity for each key of the actor (a grid of the system
    // or one an emitter writes and another reads), and the emitters it reads.
    keyed:=make(map[string]base.Entity_Id,allocator=context.temp_allocator)
    for i in 0..<written.count {
        if len(written.grids[i])==0 && len(written.bindings[i])==0 {continue}
        bind_add :: proc(c:^unreal_scene.Context,parent:base.Entity_Id,key,resource:string,target:base.Entity_Id,index:^int) -> bool {
            b:=vfx.Particle_Binding{emitter=core.Entity(parent),entity=core.Entity(target)}
            base.text_set(b.resource[:],resource)
            be,made:=unreal_scene.entity_make(c,parent,fmt.tprintf("%s/bind_%d",key,index^),resource,mm.TRANSFORM_IDENTITY)
            index^+=1
            return made && unreal_scene.component_set(c,be,"Particle_Binding",&b)
        }
        sources:=0
        for grid in written.grids[i] {
            child,known:=keyed[grid.key]
            if !known {
                child_made:bool
                child,child_made=unreal_scene.entity_make(c,targets[i],fmt.tprintf("%s/%s",key,grid.key),grid.key,mm.TRANSFORM_IDENTITY)
                if !child_made {return false}
                keyed[grid.key]=child
                g:=vfx.Particle_Grid{cells=grid.cells,cell_size=grid.cell_size,layers=min(grid.layers,vfx.GRID_LAYERS)}
                // Each grid of the world has a name of its own: the program finds it by the binding.
                unique:=fmt.tprintf("%08x_%s",u32(base.name_hash(fmt.tprintf("%s/%s",key,grid.key))),grid.resource)
                unique=unique[:min(len(unique),vfx.GRID_NAME_BYTES-1)]
                base.text_set(g.name[:],unique)
                if !unreal_scene.component_set(c,child,"Particle_Grid",&g) {return false}
                if target,given:=textures[grid.user];grid.user!="" && given {
                    texture:=vfx.Particle_World_Texture{}
                    if !unreal_scene.component_set(c,child,"Particle_World_Texture",&texture) {return false}
                    unreal_scene.texture_read_add(c,{texture=target,include="vfx_world_texture.slang",function="vfx_world_texture_uv",name=unique})
                }
            }
            if !bind_add(c,targets[i],key,grid.resource,child,&sources) {return false}
        }
        for binding in written.bindings[i] {
            if !binding.level {continue}
            // The actor of the level the component names, by the name of its object
            // with its number (Statue_2).
            named:=niagara_mesh_actor(d,ref)
            for actor,other in d.actors {
                if named=="" || object_numbered_name(d,actor.ref)!=named {continue}
                if entity,placed:=unreal_scene.actor_entity(c,other);placed {
                    if !bind_add(c,targets[i],key,binding.resource,entity,&sources) {return false}
                }
            }
            if named=="" {unreal_scene.warn(c,"%s: %s reads the mesh of no actor of the level",label,binding.resource)}
        }
    }
    return true
}

// The render targets a Niagara component gives the parameters of its system,
// by parameter: their object paths. InstanceParameterOverrides maps each
// variable, saved natively as its name and then its type, to a variant whose
// Object is the texture.
@(private)
niagara_component_textures :: proc(d:^level.Document,ref:level.Ref) -> map[string]string {
    out:=make(map[string]string,allocator=context.temp_allocator)
    f,error:=level.property(d,ref,"InstanceParameterOverrides")
    if error.code!=.None || f.property==nil || f.origin!=.Authored {return out}
    data:=f.property.data
    raw,raw_error:=unreal.span_bytes(f.pkg,data)
    if raw_error.code!=.None || len(raw)<8 {return out}
    count,_:=endian.get_i32(raw[4:],.Little)
    at,end:=data.offset+8,data.offset+data.size
    for _ in 0..<count {
        if at+8>end {break}
        name:=niagara_name_at(f.pkg,raw[at-data.offset:])
        at+=8
        kind,kind_error:=unreal.properties_open(f.pkg,{at,end-at},false,context.temp_allocator)
        if kind_error.code!=.None {break}
        at=kind.source.offset+kind.source.size
        variant,variant_error:=unreal.properties_open(f.pkg,{at,end-at},false,context.temp_allocator)
        if variant_error.code!=.None {break}
        at=variant.source.offset+variant.source.size
        object:=value_object(f.pkg,unreal.property_find(f.pkg,&variant,"Object"))
        target,resolved:=object_resolve(d,ref,object)
        if name=="" || !resolved || class_name(d,target)!="TextureRenderTarget2D" {continue}
        if path,path_error:=level.object_path(d,ref,object,context.temp_allocator);path_error.code==.None {out[name]=path}
    }
    return out
}

// Seconds an effect gives what never ends in Unreal: a particle that only its
// program or the end of its emitter takes away, a cycle the system repeats.
UNENDING_SECONDS :: f32(3600)

// What an effect starts from before the modules or parameters of Unreal say
// otherwise: what an emitter of Unreal does with none of them. The color of
// an unlit particle is what the exposed image shows, as the emissive of the
// particle materials of Unreal looks under the exposure of its levels.
@(private)
UNREAL_PARTICLE_DEFAULTS :: effect.Particle_Info{
    duration=1,shape=.Point,
    lifetime={1,1},size={0.01,0.01},colors={{1,1,1,1},{1,1,1,1}},intensity=1,emission_mode=.Relative,
    blend=.Alpha,distortion=effect.PARTICLE_DEFAULTS.distortion,lit=true,flipbook={1,1},
    flipbook_motion_scale=effect.PARTICLE_DEFAULTS.flipbook_motion_scale,
    size_over_life=effect.PARTICLE_CURVE_ONE,
    color_over_life={colors={0..<effect.PARTICLE_CURVE_KEYS={1,1,1,1}},times={0,1,1,1,1,1,1,1}},
}

// ---------------------------------------------------------------- reading

// The object an object property of ref names, opened from its package or
// another; false for none, a null one or a class of a script package. One
// ref does not save is that of its archetype (the template of a component a
// Blueprint adds), named from the package of the archetype.
@(private)
object_at :: proc(d:^level.Document,ref:level.Ref,name:string) -> (target:level.Ref,ok:bool) {
    f,error:=level.property(d,ref,name)
    if error.code!=.None || f.property==nil {return}
    return object_resolve(d,f.owner,value_object(f.pkg,f.property))
}

@(private)
object_resolve :: proc(d:^level.Document,ref:level.Ref,object:unreal.Object_Ref) -> (target:level.Ref,ok:bool) {
    if object==0 {return}
    resolved,native,error:=level.resolve(d,ref,object)
    return resolved,error.code==.None && !native
}

// The objects an array property of ref names, in order; those that do not
// open are left out.
@(private)
objects_at :: proc(d:^level.Document,ref:level.Ref,name:string) -> []level.Ref {
    f,error:=level.property(d,ref,name)
    if error.code!=.None || f.property==nil || f.origin!=.Authored {return nil}
    view,view_error:=unreal.property_array(f.pkg,f.property)
    if view_error.code!=.None {return nil}
    refs,refs_error:=unreal.array_object_refs(f.pkg,view,context.temp_allocator)
    if refs_error.code!=.None {return nil}
    out:=make([dynamic]level.Ref,context.temp_allocator)
    for object in refs {
        if target,ok:=object_resolve(d,ref,object);ok {append(&out,target)}
    }
    return out[:]
}

// The class of an object, without its package: "ParticleModuleSize".
@(private)
class_name :: proc(d:^level.Document,ref:level.Ref) -> string {
    p:=level.library_package(d.library,int(ref.pkg))
    if ref.object<=0 || int(ref.object)>len(p.exports) {return ""}
    return level.class_of(p,p.exports[int(ref.object)-1].class).name
}

// The name of an object of its package.
@(private)
object_name :: proc(d:^level.Document,ref:level.Ref) -> string {
    p:=level.library_package(d.library,int(ref.pkg))
    name,ok:=unreal.reference_name(p,ref.object)
    return unreal.name_plain(p,name) if ok else ""
}

// The name of the object as its paths say it: with the number of its name.
@(private)
object_numbered_name :: proc(d:^level.Document,ref:level.Ref) -> string {
    p:=level.library_package(d.library,int(ref.pkg))
    name,ok:=unreal.reference_name(p,ref.object)
    return unreal.name_text(p,name,context.temp_allocator) if ok else ""
}

// The fields of a struct property of ref, older tagged layouts too.
@(private)
Struct_Fields :: struct {list:unreal.Property_List,p:^unreal.Package,ok:bool}

@(private)
struct_at :: proc(d:^level.Document,ref:level.Ref,name:string) -> (s:Struct_Fields) {
    f,error:=level.property(d,ref,name)
    if error.code!=.None || f.property==nil {return}
    list,list_error:=unreal.property_tagged_struct(f.pkg,f.property,true,context.temp_allocator)
    if list_error.code!=.None {return}
    return {list,f.pkg,true}
}

@(private)
struct_field :: proc(s:^Struct_Fields,name:string) -> ^unreal.Property {
    if !s.ok {return nil}
    return unreal.property_find(s.p,&s.list,name)
}

// A number or a vector of a property as three floats: a number in all three.
@(private)
value_vector :: proc(p:^unreal.Package,property:^unreal.Property) -> (v:[3]f32,ok:bool) {
    if property==nil {return}
    value,error:=unreal.property_value(p,property,context.temp_allocator)
    if error.code!=.None {return}
    #partial switch value.kind {
    case .Real:     return {f32(value.real),f32(value.real),f32(value.real)},true
    case .Signed:   return {f32(value.signed),f32(value.signed),f32(value.signed)},true
    case .Unsigned: return {f32(value.unsigned),f32(value.unsigned),f32(value.unsigned)},true
    case .Real_Vector:
        for i in 0..<min(int(value.vector_count),3) {v[i]=f32(value.vector[i])}
        return v,true
    }
    return
}

@(private)
value_color :: proc(p:^unreal.Package,property:^unreal.Property) -> (v:[4]f32,ok:bool) {
    if property==nil {return}
    value,error:=unreal.property_value(p,property,context.temp_allocator)
    if error.code!=.None || value.kind!=.Real_Vector || value.vector_count<3 {return}
    v={f32(value.vector[0]),f32(value.vector[1]),f32(value.vector[2]),1}
    if value.vector_count>3 {v[3]=f32(value.vector[3])}
    return v,true
}

// A bool property, or a number as one; default without it.
@(private)
value_flag :: proc(p:^unreal.Package,property:^unreal.Property,default:bool) -> bool {
    if property==nil {return default}
    v,error:=unreal.property_value(p,property)
    if error.code!=.None {return default}
    #partial switch v.kind {
    case .Boolean: return v.boolean
    case .Signed: return v.signed!=0
    case .Unsigned: return v.unsigned!=0
    case .Real: return v.real!=0
    }
    return default
}

@(private)
value_object :: proc(p:^unreal.Package,property:^unreal.Property) -> unreal.Object_Ref {
    if property==nil {return 0}
    value,error:=unreal.property_value(p,property,context.temp_allocator)
    if error.code!=.None || value.kind!=.Object {return 0}
    return value.object
}

@(private)
vector_of :: proc(d:^level.Document,ref:level.Ref,name:string) -> (v:[3]f32,ok:bool) {
    f,error:=level.property(d,ref,name)
    if error.code!=.None || f.property==nil {return}
    return value_vector(f.pkg,f.property)
}

@(private)
real :: proc(d:^level.Document,ref:level.Ref,name:string,default:f32) -> f32 {
    value,_:=level.real_of(d,ref,name,f64(default))
    return f32(value)
}

// ---------------------------------------------------------------- values over time

DIST_KEYS :: 32

// A value a module gives a particle: between min and max at its start, or
// along keys over a time from 0 to 1 (of its life, or of the cycle). A
// number is in x.
Dist :: struct {
    min,max:[3]f32,
    times:[DIST_KEYS]f32,
    values:[DIST_KEYS][3]f32,
    key_count:int,
    found:bool,
}

dist_mean :: proc(d:Dist) -> [3]f32 {return (d.min+d.max)*0.5}

// The value of a curve at a time, between its keys.
dist_at :: proc(d:Dist,time:f32) -> [3]f32 {
    if d.key_count==0 {return dist_mean(d)}
    times,values:=d.times,d.values
    return vfx.keys_at(times[:d.key_count],values[:d.key_count],time)
}

// A Cascade distribution of a module (RawDistributionFloat or
// RawDistributionVector): the table the package baked from it, which is
// what Unreal samples as particles run, else the object it names (constant,
// uniform or a curve), else the range the package keeps with it.
@(private)
cascade_dist :: proc(d:^level.Document,module:level.Ref,name:string) -> (out:Dist) {
    s:=struct_at(d,module,name)
    if !s.ok {return}
    out.found=true
    if table,baked:=cascade_table(s.p,struct_field(&s,"Table"));baked {return table}
    if v,ok:=value_vector(s.p,struct_field(&s,"MinValueVec"));ok {out.min=v} else if v,ok=value_vector(s.p,struct_field(&s,"MinValue"));ok {out.min=v}
    if v,ok:=value_vector(s.p,struct_field(&s,"MaxValueVec"));ok {out.max=v} else if v,ok=value_vector(s.p,struct_field(&s,"MaxValue"));ok {out.max=v}
    distribution,ok:=object_resolve(d,module,value_object(s.p,struct_field(&s,"Distribution")))
    if !ok {return}
    class:=class_name(d,distribution)
    switch {
    case strings.has_suffix(class,"Constant"):
        v,_:=vector_of(d,distribution,"Constant")
        out.min,out.max=v,v
    case strings.has_suffix(class,"Uniform"):
        out.min,_=vector_of(d,distribution,"Min")
        out.max,_=vector_of(d,distribution,"Max")
    case strings.has_suffix(class,"ConstantCurve"):
        curve:=struct_at(d,distribution,"ConstantCurve")
        points:=struct_field(&curve,"Points")
        if points==nil {return}
        view,view_error:=unreal.property_array(curve.p,points)
        if view_error.code!=.None {return}
        array,array_error:=unreal.array_tagged_structs(curve.p,view,true,context.temp_allocator)
        if array_error.code!=.None {return}
        out.min,out.max={max(f32),max(f32),max(f32)},{-max(f32),-max(f32),-max(f32)}
        for &point in array.items[:min(len(array.items),DIST_KEYS)] {
            t,_:=value_vector(curve.p,unreal.property_find(curve.p,&point,"InVal"))
            v,_:=value_vector(curve.p,unreal.property_find(curve.p,&point,"OutVal"))
            out.times[out.key_count],out.values[out.key_count]=t.x,v
            out.key_count+=1
            out.min,out.max=linalg.min(out.min,v),linalg.max(out.max,v)
        }
        if out.key_count==0 {out.min,out.max={},{}}
    }
    return
}

// The lookup table of a raw distribution (DistributionLookupTable): entries
// of EntryStride floats from TimeBias, one every 1/TimeScale of the time it
// is sampled at. Op None keeps one value an entry; Random and Extreme the
// least and the most, SubEntryStride floats each, between which each
// particle takes one. False for a table never baked (Op Uninitialized).
@(private)
cascade_table :: proc(p:^unreal.Package,property:^unreal.Property) -> (out:Dist,ok:bool) {
    RDO_NONE :: 1
    if property==nil {return}
    list,error:=unreal.property_tagged_struct(p,property,true,context.temp_allocator)
    if error.code!=.None {return}
    field :: proc(p:^unreal.Package,list:^unreal.Property_List,name:string) -> f64 {
        value,_:=level.value_real(p,unreal.property_find(p,list,name),0)
        return value
    }
    op,count,stride,sub:=int(field(p,&list,"Op")),int(field(p,&list,"EntryCount")),int(field(p,&list,"EntryStride")),int(field(p,&list,"SubEntryStride"))
    scale,bias:=f32(field(p,&list,"TimeScale")),f32(field(p,&list,"TimeBias"))
    if op==0 || count<1 || stride<1 {return}
    if op==RDO_NONE {sub=stride} else if sub<1 {sub=stride/2}
    values:=property_floats(p,unreal.property_find(p,&list,"Values"))
    if sub<1 || sub>3 || len(values)<count*stride || op!=RDO_NONE && stride<sub*2 {return}
    entry :: proc(values:[]f32,at,sub:int) -> (v:[3]f32) {
        for i in 0..<3 {v[i]=values[at+min(i,sub-1)]}
        return
    }
    low,high:=entry(values,0,sub),entry(values,op==RDO_NONE?0:sub,sub)
    out.found=true
    out.min,out.max=low,high
    if count==1 {return out,true}
    // A curve: its keys are the middle of each entry, at most DIST_KEYS of them spread evenly.
    keys:=min(count,DIST_KEYS)
    for k in 0..<keys {
        i:=k if count<=DIST_KEYS else int(math.round(f32(k)*f32(count-1)/f32(keys-1)))
        lo,hi:=entry(values,i*stride,sub),entry(values,i*stride+(op==RDO_NONE?0:sub),sub)
        out.times[k]=bias+(f32(i)/scale if scale>0 else 0)
        out.values[k]=(lo+hi)*0.5
        out.min,out.max=linalg.min(out.min,lo),linalg.max(out.max,hi)
    }
    out.key_count=keys
    return out,true
}

// A vector of Unreal (centimetres, Z up) in Mirai's space, metres.
@(private)
to_mirai :: proc(v:[3]f32) -> [3]f32 {return level.point_to_mirai({f64(v.x),f64(v.y),f64(v.z)})}

// A range of vectors of Unreal in Mirai's space, each axis from its least to its most.
@(private)
range_to_mirai :: proc(lo,hi:[3]f32) -> (a,b:[3]f32) {
    p,q:=to_mirai(lo),to_mirai(hi)
    return linalg.min(p,q),linalg.max(p,q)
}

// A gradient of Unreal: colors above 1 give their peak to the intensity of the effect.
@(private)
gradient_peak_set :: proc(g:^effect.Particle_Gradient,info:^effect.Particle_Info) {
    peak:=f32(1)
    for key in g.colors {peak=max(peak,key.r,key.g,key.b)}
    for &key in g.colors {key.rgb/=peak}
    info.intensity*=peak
}

// A color of Unreal: one above 1 gives its peak to the intensity of the effect.
@(private)
colors_set :: proc(info:^effect.Particle_Info,lo,hi:[4]f32) {
    peak:=max(lo.r,lo.g,lo.b,hi.r,hi.g,hi.b,1)
    info.intensity=peak
    info.colors={{lo.r/peak,lo.g/peak,lo.b/peak,clamp(lo.a,0,1)},{hi.r/peak,hi.g/peak,hi.b/peak,clamp(hi.a,0,1)}}
}

// How a material of Unreal draws particles: how it blends, whether light
// falls on it, how far it shifts what is behind it, and the motion vectors of
// the frames of its flipbook.
@(private)
Material_Look :: struct {
    blend:effect.Particle_Blend,
    lit:bool,
    distortion:f32,     // of Distort: metres
    motion:level.Ref,   // the texture of the motion vectors; object 0 for none
    motion_name:string, // the parameter that gives it
    motion_scale:f32,   // tiles the full value moves a texel
    motion_scaled:bool, // a parameter gives motion_scale
}

// The parents a material instance is read through.
@(private)
MATERIAL_CHAIN_MAX :: 16

// Metres Mirai's distortion shifts by for each unit a refraction is above
// one (the IOR of air). Unreal shifts by a share of the screen, the same at
// every distance: about 0.44 of a view 1920 pixels wide per unit, over the
// tangent of half its field of view, which is 0.88 m where the particle is
// one metre from the camera.
@(private)
DISTORTION_PER_REFRACTION :: f32(0.88)

// The save of the UE5 main stream from which a material keeps its refraction
// as RefractionMethod, None when it is not saved.
@(private)
UE5_MATERIAL_REFRACTION_MODE_NONE :: 100

// How a material of Unreal draws particles: its BlendMode, ShadingModel and
// refraction, the closest of its instances that sets them first; and the
// motion vectors its parameters give.
@(private)
material_look :: proc(d:^level.Document,material:level.Ref) -> (look:Material_Look) {
    look.blend,look.lit=.Alpha,true
    look.distortion=effect.PARTICLE_DEFAULTS.distortion
    look.motion_scale=effect.PARTICLE_DEFAULTS.flipbook_motion_scale
    mode,shading:string
    moded,shaded:bool
    current,master:=material,material
    for _ in 0..<MATERIAL_CHAIN_MAX {
        master=current
        if !moded {mode,moded=level.enum_of(d,current,"BlendMode","")}
        if !shaded {shading,shaded=level.enum_of(d,current,"ShadingModel","")}
        overrides:=struct_at(d,current,"BasePropertyOverrides")
        if !moded && value_flag(overrides.p,struct_field(&overrides,"bOverride_BlendMode"),false) {
            mode,moded=level.value_enum(overrides.p,struct_field(&overrides,"BlendMode"),"BLEND_Opaque")
        }
        if !shaded && value_flag(overrides.p,struct_field(&overrides,"bOverride_ShadingModel"),false) {
            shading,shaded=level.value_enum(overrides.p,struct_field(&overrides,"ShadingModel"),"MSM_DefaultLit")
        }
        parent,ok:=object_at(d,current,"Parent")
        if !ok {break}
        current=parent
    }
    look.lit=!shaded || shading!="MSM_Unlit"
    switch mode {
    case "BLEND_Additive": look.blend=.Additive
    case "BLEND_Modulate": look.blend=.Multiply
    }
    parameters:=material_parameters(d,material,master)
    if moded && mode!="BLEND_Opaque" && mode!="BLEND_Masked" {
        if refracts,strength,known:=material_refraction(d,master,parameters);refracts {
            look.blend=.Distort
            if known {look.distortion=DISTORTION_PER_REFRACTION*strength}
        }
    }
    for parameter in parameters {
        key:=parameter_key(parameter.name)
        if parameter.texture.object!=0 {
            if look.motion.object==0 && (strings.contains(key,"motionvec") || strings.contains(key,"flipbookmotion")) {
                look.motion,look.motion_name=parameter.texture,parameter.name
            }
            continue
        }
        if look.motion_scaled || !strings.contains(key,"motion") {continue}
        for word in ([]string{"strength","scale","intensity","amount","distortion"}) {
            if strings.contains(key,word) {
                look.motion_scale,look.motion_scaled=max(parameter.value,0),true
                break
            }
        }
    }
    return
}

// A parameter of a material: the texture it names, or its number.
@(private)
Material_Parameter :: struct {name:string,value:f32,texture:level.Ref}

// The parameters of a material instance: those it and its parents set, the
// closest first, then the defaults of the expressions of master, the material
// at the root of its parents. Those of the layers of a stack are left out.
@(private)
material_parameters :: proc(d:^level.Document,instance,master:level.Ref) -> []Material_Parameter {
    out:=make([dynamic]Material_Parameter,context.temp_allocator)
    current:=instance
    for _ in 0..<MATERIAL_CHAIN_MAX {
        if current==master {break}
        for array in ([]string{"ScalarParameterValues","TextureParameterValues"}) {
            f,error:=level.property(d,current,array)
            if error.code!=.None || f.property==nil || f.origin!=.Authored {continue}
            view,view_error:=unreal.property_array(f.pkg,f.property)
            if view_error.code!=.None {continue}
            items,items_error:=unreal.array_tagged_structs(f.pkg,view,true,context.temp_allocator)
            if items_error.code!=.None {continue}
            for &item in items.items {
                name,layer,named:=material.list_parameter(f.pkg,&item)
                if !named || name=="" || layer.association!=.Global {continue}
                value:=unreal.property_find(f.pkg,&item,"ParameterValue")
                if array=="ScalarParameterValues" {
                    number,_:=level.value_real(f.pkg,value,0)
                    append(&out,Material_Parameter{name=name,value=f32(number)})
                } else if texture,ok:=object_resolve(d,current,value_object(f.pkg,value));ok {
                    append(&out,Material_Parameter{name=name,texture=texture})
                }
            }
        }
        parent,ok:=object_at(d,current,"Parent")
        if !ok {break}
        current=parent
    }
    p:=level.library_package(d.library,int(master.pkg))
    for item,i in p.exports {
        class:=level.class_of(p,item.class).name
        if !strings.has_prefix(class,"MaterialExpression") || !strings.contains(class,"Parameter") {continue}
        expression:=level.Ref{master.pkg,unreal.Object_Ref(i+1)}
        name,named:=level.name_of(d,expression,"ParameterName")
        if !named || name=="" {continue}
        switch {
        case strings.contains(class,"TextureSampleParameter") || strings.contains(class,"TextureObjectParameter"):
            if texture,ok:=object_at(d,expression,"Texture");ok {append(&out,Material_Parameter{name=name,texture=texture})}
        case strings.contains(class,"ScalarParameter"):
            append(&out,Material_Parameter{name=name,value=real(d,expression,"DefaultValue",0)})
        }
    }
    return out[:]
}

// A parameter name as it is matched: lowercase, without spaces, '_' or '-'.
@(private)
parameter_key :: proc(name:string) -> string {
    b:=strings.builder_make(0,len(name),context.temp_allocator)
    for c in transmute([]u8)name {
        if c==' ' || c=='_' || c=='-' {continue}
        strings.write_byte(&b,c+32 if c>='A' && c<='Z' else c)
    }
    return strings.to_string(b)
}

// Whether a translucent material shifts what is behind it, and by how much
// its refraction is above one (the IOR of air) when a constant or a
// parameter gives it: its Refraction input (on its editor-only data from
// UE5) is connected, or it says it distorts, and its refraction method is
// not None. Before RefractionMethod, a material refracted by its
// RefractionMode; from it, one that does not save the method refracts not.
@(private)
material_refraction :: proc(d:^level.Document,master:level.Ref,parameters:[]Material_Parameter) -> (refracts:bool,strength:f32,known:bool) {
    method,saved:=level.enum_of(d,master,"RefractionMethod","")
    if !saved {
        main,_:=unreal.custom_version(level.library_package(d.library,int(master.pkg)),unreal.UE5_MAIN_STREAM_VERSION)
        method="RM_None"
        if main<UE5_MATERIAL_REFRACTION_MODE_NONE {method,_=level.enum_of(d,master,"RefractionMode","RM_IndexOfRefraction")}
    }
    if method=="RM_None" {return}
    inputs:=master
    if data,ok:=object_at(d,master,"MaterialEditorOnlyData");ok {inputs=data}
    input:material.Input
    if f,error:=level.property(d,inputs,"Refraction");error.code==.None && f.property!=nil && f.origin==.Authored {
        input,_=material.input_read(f.pkg,f.property)
    }
    uses,_:=level.bool_of(d,master,"bUsesDistortion",false)
    connected:=input.expression!=0 || input.use_constant
    if !connected && !uses {return}
    // A 2D offset is a shift of its own and one from F0 an IOR of the specular: neither is a number here.
    if method!="RM_IndexOfRefraction" && method!="RM_PixelNormalOffset" {return true,0,false}
    value:f32
    switch {
    case input.expression!=0:
        expression,ok:=object_resolve(d,inputs,input.expression)
        if !ok {return true,0,false}
        switch class_name(d,expression) {
        case "MaterialExpressionConstant":
            value=real(d,expression,"R",0)
        case "MaterialExpressionScalarParameter":
            name,_:=level.name_of(d,expression,"ParameterName")
            found:=false
            for parameter in parameters {
                if parameter.texture.object==0 && strings.equal_fold(parameter.name,name) {value,found=parameter.value,true;break}
            }
            if !found {return true,0,false}
        case:
            return true,0,false
        }
    case input.use_constant:
        value=input.constant.x
    case:
        return true,0,false
    }
    strength=abs(value-1)
    // A refraction of one shifts nothing: the material draws as its blend says.
    if strength<1e-4 {return false,0,true}
    return true,strength,true
}

// The material of a particle system as Mirai's, with how it blends and is
// lit, how far it distorts and the motion vectors between the frames of its
// flipbook. frames_blend: Unreal blends each frame into the next, which
// motion vectors move.
@(private)
material_set :: proc(c:^unreal_scene.Context,info:^effect.Particle_Info,owner:level.Ref,name:string,frames_blend:bool) {
    path:=level.path_of(c.d,owner,name)
    if path=="" {return}
    if id,ok:=unreal_scene.material_import(c,path);ok {info.material=id}
    material,found:=object_at(c.d,owner,name)
    if !found {return}
    look:=material_look(c.d,material)
    info.blend,info.lit=look.blend,look.lit
    if look.blend==.Distort {
        if effect.particle_field_applies(info,"distortion") {
            info.distortion=look.distortion
        } else {
            info.blend=.Alpha
            unreal_scene.warn(c,"%s distorts what is behind it in Unreal; Mirai's mesh particles do not",path)
        }
    }
    if look.motion.object==0 || !effect.particle_field_applies(info,"flipbook_motion") || info.flipbook.x*info.flipbook.y<2 {return}
    if !frames_blend {
        unreal_scene.warn(c,"%s moves the frames of its flipbook by %s, which Unreal shows one at a time; Mirai cross-fades them",path,look.motion_name)
        return
    }
    id,written:=motion_texture(c,look.motion)
    if !written {return}
    info.flipbook_motion=id
    if look.motion_scaled {
        info.flipbook_motion_scale=look.motion_scale
    } else {
        info.flipbook_motion_scale=effect.PARTICLE_DEFAULTS.flipbook_motion_scale
        unreal_scene.warn(c,"%s: no parameter gives the strength of %s; its full value moves a texel %g tiles",path,look.motion_name,info.flipbook_motion_scale)
    }
}

// The motion vectors of a flipbook as a .tex of the import, once for every
// emitter that draws with them.
@(private)
motion_texture :: proc(c:^unreal_scene.Context,texture:level.Ref) -> (id:base.Asset_Id,ok:bool) {
    written:=particles_import(c)
    if written==nil {return}
    if known,seen:=written.motions[texture];seen {return known,known!={}}
    built,built_ok:=texture_write(c,texture,.Vectors)
    written.motions[texture]=built.id
    return built.id,built_ok
}
