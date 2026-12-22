package unreal_shapes_editor

import "core:math"
import "core:math/linalg"
import "project:plugins/unreal/editor/level"
import unreal_scene "project:plugins/unreal/editor/scene"
import volume "mirai:engine/volume"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"
import shapes "plugins:shapes/runtime"

// The spline meshes of an Unreal level imported by the editor: the entity
// the importer makes of a SplineMeshComponent shows its static mesh, and
// this bridge lays it along the same curve with a Spline and a Spline_Mesh.
// The curve goes through the axes of the import (level.SPACE); its offsets
// move its points, and its up and roll become the roll of each point over the
// vertical. Unreal stretches one copy of the mesh over the curve, Mirai lays
// as many as fit. It collides where its BodyInstance does (a spline mesh does
// not by default), with the collision of its mesh bent.
@(storage)
Shapes_Unreal :: struct {provider:unreal_scene.Translator_Provider}

shapes_unreal_default :: proc() -> (s:Shapes_Unreal) {
    s.provider.count=1
    s.provider.translators[0]={classes={0="SplineMeshComponent"},component=spline_mesh_lay}
    return
}

// Of each ForwardAxis of Unreal (X, Y, Z): the axis of the mesh in Mirai
// along the curve, and the one along the up of the curve (Z, X and Y of the
// mesh in Unreal's space).
@(private)
BEND_AXES :: [3][2]shapes.Bend_Axis{{.Negative_Z,.Y},{.X,.Negative_Z},{.Y,.X}}

// What of a spline mesh its Spline_Mesh does not say.
Spline_Loss :: enum u8 {Scale,Mirror,Boundary}

@(private) LAID_ERROR :: f32(0.005) // m a Spline may leave the curve of Unreal
@(private) LAID_SPANS :: 32
@(private) LAID_PROBES :: 4 // of the curve in each span

// The curve of a spline mesh at a share of it, in Mirai: where it passes with
// its offset, and how much it rolls over the up a Spline has there.
@(private)
spline_point :: proc(s:level.Spline_Mesh,up:[3]f32,smooth:bool,a:f64) -> (at:[3]f32,roll:f32) {
    a2,a3:=a*a,a*a*a
    place:=(2*a3-3*a2+1)*s.start+(a3-2*a2+a)*s.start_tangent+(a3-a2)*s.end_tangent+(3*a2-2*a3)*s.end
    toward:=(6*a2-6*a)*s.start+(3*a2-4*a+1)*s.start_tangent+(3*a2-2*a)*s.end_tangent+(6*a-6*a2)*s.end
    across :: proc(direction,up:[3]f32) -> (right,over:[3]f32) {
        right=linalg.cross(direction,up)
        right=linalg.length2(right)>1e-6?linalg.normalize(right):{1,0,0}
        return right,linalg.normalize0(linalg.cross(right,direction))
    }
    direction:=linalg.normalize0(level.point_to_mirai(toward))
    right,over:=across(direction,up)
    eased:=smooth?a*a*(3-2*a):a
    offset:=linalg.lerp(s.start_offset,s.end_offset,eased)/100
    at=level.point_to_mirai(place)+right*f32(offset.x)+over*f32(offset.y)
    turn:=f32(math.lerp(s.start_roll,s.end_roll,eased))
    lifted:=math.cos(turn)*over+math.sin(turn)*right
    plain_right,plain_over:=across(direction,{0,1,0})
    return at,math.atan2(linalg.dot(lifted,plain_right),linalg.dot(lifted,plain_over))
}

// The Spline and the Spline_Mesh of a spline mesh of Unreal: its SplineParams,
// ForwardAxis ("X", "Y" or "Z"), SplineUpDir, bSmoothInterpRollScale and
// SplineBoundaryMin and Max. False for another forward axis.
spline_laid :: proc(s:level.Spline_Mesh,forward:string,up:[3]f64,smooth:bool,boundary:[2]f64) -> (path:volume.Spline,lay:shapes.Spline_Mesh,lost:bit_set[Spline_Loss],ok:bool) {
    axis:int
    switch forward {
    case "X": axis=0
    case "Y": axis=1
    case "Z": axis=2
    case: return
    }
    axes:=BEND_AXES
    lay.forward,lay.mesh_up=axes[axis][0],axes[axis][1]
    scales:=[4]f64{s.start_scale.x,s.start_scale.y,s.end_scale.x,s.end_scale.y}
    for v in scales {
        lay.scale+=f32(abs(v))/len(scales)
        if v<0 {lost+={.Mirror}}
        if abs(abs(v)-abs(scales[0]))>0.01 {lost+={.Scale}}
    }
    if abs(boundary.y-boundary.x)>1e-8 {lost+={.Boundary}}
    above:=linalg.normalize0(level.point_to_mirai(up))
    for spans:=1;spans<=LAID_SPANS;spans*=2 {
        path.count=u16(spans+1)
        for &p,i in path.points[:spans+1] {
            p={width=1}
            p.position,p.roll=spline_point(s,above,smooth,f64(i)/f64(spans))
            if i>0 {
                before:=path.points[i-1].roll
                p.roll=before+math.remainder(p.roll-before,math.TAU)
            }
        }
        worst:f32
        for i in 0..<spans {
            for k in 0..=LAID_PROBES {
                f:=f32(k)/LAID_PROBES
                got,_:=mm.path_at(path.points[:spans+1],i,f)
                want,_:=spline_point(s,above,smooth,(f64(i)+f64(f))/f64(spans))
                worst=max(worst,linalg.length(got.position-want))
            }
        }
        if worst<=LAID_ERROR {break}
    }
    return path,lay,lost,true
}

spline_mesh_lay :: proc(c:^unreal_scene.Context,a,k:int,e:base.Entity_Id) {
    unreal_scene.zone(c,"shapes.spline_mesh")
    d:=c.d
    ref:=d.components[k].ref
    s,read:=level.spline_mesh_of(d,ref)
    forward,_:=level.enum_of(d,ref,"ForwardAxis","X")
    up,_:=level.vector_of(d,ref,"SplineUpDir",{0,0,1})
    smooth,_:=level.bool_of(d,ref,"bSmoothInterpRollScale",false)
    low,_:=level.real_of(d,ref,"SplineBoundaryMin",0)
    high,_:=level.real_of(d,ref,"SplineBoundaryMax",0)
    path,lay,lost,made:=spline_laid(s,forward,up,smooth,{low,high})
    if !read || !made || len(volume.spline_points(&path))==0 || !(lay.scale>0) {
        unreal_scene.warn(c,"%s: the spline of %s could not be read or is out of range; its mesh is drawn straight",d.actors[a].label,d.components[k].name)
        return
    }
    if .Mirror in lost {unreal_scene.warn(c,"%s: %s mirrors its mesh across its spline; Mirai lays it as it is",d.actors[a].label,d.components[k].name)}
    if .Scale in lost {unreal_scene.warn(c,"%s: %s stretches its mesh across its spline; Mirai lays it at their mean, %.3g",d.actors[a].label,d.components[k].name,lay.scale)}
    if .Boundary in lost {unreal_scene.warn(c,"%s: %s bends a part of its mesh; Mirai lays the whole of it along the spline",d.actors[a].label,d.components[k].name)}
    if !unreal_scene.component_set(c,e,"Spline",&path) || !unreal_scene.component_set(c,e,"Spline_Mesh",&lay) {return}
    profile,enabled,_:=level.component_collision(d,ref,"NoCollision")
    if use,_:=level.bool_of(d,ref,"bUseDefaultCollision",false);use {
        if body,has:=unreal_scene.mesh_body(c,level.path_of(d,ref,"StaticMesh"));has && body.profile!="" {profile=body.profile}
    }
    if !level.profile_collides(profile,enabled) {return}
    collider:=phys.COLLIDER_DEFAULT
    collider.kind=.External
    unreal_scene.component_set(c,e,"Collider",&collider)
}
