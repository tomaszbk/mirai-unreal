package uasset

import "core:strings"
import "mirai:asset"
import material "project:plugins/unreal/editor/material"

// What stands for the content of /Engine when no Unreal installation is
// mounted: a material of the engine, or one that reads a texture, function,
// collection or parent of the engine, is a grid (GRID_SOURCE, a program the
// import writes in the project), as Unreal shows its own WorldGridMaterial
// when a material is missing. With /Engine mounted, the content of Unreal is
// read as it is.

ENGINE_PREFIX :: "/Engine/"
GRID_PROGRAM :: "Unreal_Grid"

// A neutral grey with a line every metre of the world and a darker one every
// ten, each face on the two axes of the world its normal is most across.
// Lines thinner than a pixel fade into their share of the cell.
GRID_SOURCE :: `//! mirai surface Unreal_Grid
namespace Unreal_Grid {
struct Parameters {};
float lines(float2 place, float2 pixel, float width) {
    float2 covered=1.0-smoothstep(width-max(pixel,1e-5),width+max(pixel,1e-5),abs(frac(place+0.5)-0.5));
    covered=lerp(covered,saturate(2.0*width),saturate(pixel*2.0-1.0));
    return max(covered.x,covered.y);
}
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_default(ctx);
    float3 place=ctx.world_position+origin_wrap(ctx.origin,float3(10.0));
    float3 pixel=abs(ctx.position_dx)+abs(ctx.position_dy);
    float3 n=abs(ctx.vertex_normal);
    float2 a=n.x>=n.y && n.x>=n.z ? place.yz : n.y>=n.z ? place.xz : place.xy;
    float2 da=n.x>=n.y && n.x>=n.z ? pixel.yz : n.y>=n.z ? pixel.xz : pixel.xy;
    float line=max(lines(a,da,0.01)*0.6,lines(a*0.1,da*0.1,0.004));
    s.base_color=lerp(float3(0.42),float3(0.2),line);
    s.roughness=0.7;
    return s;
}
}
`

// Whether path names content of /Engine that no mount holds.
engine_missing :: proc(lib:^material.Library,path:string) -> bool {
    if !strings.has_prefix(path,ENGINE_PREFIX) {return false}
    _,found:=material.object_find(lib,path)
    return !found
}

// The content of /Engine that no mount holds that a translation reads: a
// texture, a function or a collection; "" when it reads none.
engine_missing_read :: proc(lib:^material.Library,t:^material.Translated_Material) -> string {
    for path in t.missing {if strings.has_prefix(path,ENGINE_PREFIX) {return path}}
    for ref in t.graph.textures {if engine_missing(lib,ref.path) {return ref.path}}
    return ""
}

// The content of /Engine that a failed translation needed and no mount
// holds, as its error names it (a parent); "" for another failure.
engine_missing_named :: proc(lib:^material.Library,message:string) -> string {
    at:=strings.index(message,ENGINE_PREFIX)
    if at<0 {return ""}
    path:=message[at:]
    if end:=strings.index_byte(path,' ');end>=0 {path=path[:end]}
    return path if engine_missing(lib,path) else ""
}

// The grid as the translation of the material at path: the standard model
// drawn by GRID_SOURCE.
engine_grid :: proc(path:string) -> (t:material.Translated_Material) {
    name:=path
    if dot:=strings.last_index_byte(name,'.');dot>=0 {name=name[dot+1:]}
    t.name,t.path,t.material=name,path,GRID_PROGRAM
    t.info=asset.MATERIAL_DEFAULTS
    asset.text_set(t.info.program[:],GRID_PROGRAM)
    t.program={name=GRID_PROGRAM,source=GRID_SOURCE}
    for &image in t.images {image=material.MAP_NONE}
    return
}
